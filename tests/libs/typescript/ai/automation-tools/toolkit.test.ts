import { assert, it } from '@effect/vitest';
import { AutomationToolkit } from '@rasm/automation-tools/toolkit';
import { Action } from '@rasm/macos-automation/action';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Array, Deferred, Effect, Fiber, Formatter, Option, Record, Ref, Result, Schema, Struct } from 'effect';
import { McpSchema } from 'effect/ai';
import { FakeApplication } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeHandle = Schema.decodeUnknownEffect(Schema.Struct({ handle: Schema.String }));
const decodeEarly = Schema.decodeUnknownEffect(Schema.Struct({ early: Schema.Struct({ tool: Schema.String, ended: Schema.JsonObject }) }));
const decodeSubject = Schema.decodeUnknownEffect(Schema.Struct({ of: Schema.Struct({ description: Schema.String }) }));
const decodeSteps = Schema.decodeUnknownEffect(Schema.Struct({ steps: Schema.StructWithRest(Schema.Struct({ minItems: Schema.Int }), [Schema.Record(Schema.String, Schema.Json)]) }));
const isImage = Schema.is(McpSchema.ImageContent);

// --- [FIXTURES] ------------------------------------------------------------------------

const { instance, open } = FakeApplication;
const command = { name: 'do javascript', code: 'miscdosc', parameters: [] };
const pasteboard = Action.Pasteboard.make({ locator: 'clipboard', types: ['text/plain'], accessBehavior: 'default', content: { _tag: 'text', value: 'ultramarine' } });
const Dictionary = {
    absent: Installation.ScriptingDictionary.make({ suite: [], command: [command], class: [], 'record-type': [], 'value-type': [], enumeration: [] }),
    present: Installation.ScriptingDictionary.make({ suite: [], command: [command], class: [], 'record-type': [], 'value-type': [], enumeration: [], script: Option.some(command) }),
};
const listed = Effect.fnUntraced(function* (install: ReturnType<typeof AutomationToolkit.layer>) {
    const { client } = yield* open({ install });
    return Record.fromIterableBy((yield* client.listTools()).tools, Struct.get('name'));
});
const targeted = Effect.fnUntraced(function* (options: NonNullable<Parameters<typeof open>[0]>) {
    const { client, list } = yield* open(options);
    const opened = yield* client.callTool({ name: 'applications', arguments: { action: 'open', application: instance.instance } });
    const { handle } = yield* decodeHandle(opened.structuredContent);
    return { list, call: (name: string, given: Readonly<Record<string, Schema.Json>>) => client.callTool({ name, arguments: { handle, ...given } }) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('adds each description given to the tool it names, and loads view always but diagnostics on demand', () =>
    Effect.gen(function* () {
        const { view, execute_script, diagnostics } = yield* listed(AutomationToolkit.layer({ descriptions: { view: 'Shows the Sketchbook canvas' }, script: { description: 'Evaluates Sketchbook JavaScript', run: () => Effect.die(new Error('unexpected script')) } }));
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
        const { act } = yield* listed(AutomationToolkit.layer());
        const { steps } = yield* decodeSteps(act?.inputSchema.properties);
        const described = Formatter.formatJson(steps).split('Element or [x, y] point, with optional pen pressure and tilt');
        assert.deepStrictEqual([steps.minItems, described.length - 1], [1, 1]);
    }),
);

it.effect.each([
    { renderer: 'without a renderer', install: AutomationToolkit.layer(), offered: false },
    { renderer: 'with a renderer', install: AutomationToolkit.layer({ render: () => Effect.die(new Error('unexpected render')) }), offered: true },
])('names objects among what view shows only where it can draw them: $renderer', ({ install, offered }) =>
    Effect.gen(function* () {
        const { view } = yield* listed(install);
        const { of } = yield* decodeSubject(view?.inputSchema.properties);
        assert.strictEqual(/\bobject\b/v.test(of.description), offered);
    }),
);

it.effect('shows the object a renderer draws under its title and scaled size', () =>
    Effect.gen(function* () {
        const { call } = yield* targeted({ install: AutomationToolkit.layer({ render: ({ name }, id) => Effect.succeed({ image: Uint8Array.of(137, 80, 78, 71), title: `${name} · ${id}` }) }), client: { scale: ({ image }) => Effect.succeed({ png: image.toReversed(), width: 117, height: 43 }) } });
        const { structuredContent, content } = yield* call('view', { of: 'object', id: 'rectangle' });
        assert.deepInclude(structuredContent, { object: { title: 'Sketchbook · rectangle', width: 117, height: 43 } });
        assert.deepStrictEqual(
            content.filter(isImage).map(({ data, mimeType }) => [data, mimeType]),
            [[Uint8Array.of(71, 78, 80, 137), 'image/png']],
        );
    }),
);

it.effect.each([
    { from: 'the configured override', options: { install: AutomationToolkit.layer({ script: { description: 'Evaluates Sketchbook JavaScript', run: ({ row }, code) => Effect.succeed({ result: Option.some(`${row.name}: ${code}`), written: Result.succeed([]) }) } }) }, result: 'Sketchbook: opacity("layer 3")' },
    { from: 'the target dictionary', options: { install: AutomationToolkit.layer(), client: { dictionary: () => Effect.succeed(Dictionary.present), execute: ({ arguments: given }) => Effect.succeed({ reply: given, written: Result.succeed([]) }) } }, result: { direct: 'opacity("layer 3")' } },
] satisfies readonly { readonly from: string; readonly options: NonNullable<Parameters<typeof open>[0]>; readonly result: Schema.Json }[])('passes code unchanged to the script selected from $from', ({ options, result }) =>
    Effect.gen(function* () {
        const { call } = yield* targeted(options);
        const answered = yield* call('execute_script', { code: 'opacity("layer 3")' });
        assert.isFalse(answered.isError);
        assert.deepInclude(answered.structuredContent, { result });
    }),
);

it.effect('refuses code for a target whose dictionary has no script command', () =>
    Effect.gen(function* () {
        const { call } = yield* targeted({ install: AutomationToolkit.layer(), client: { dictionary: () => Effect.succeed(Dictionary.absent) } });
        const { isError, content } = yield* call('execute_script', { code: '1 + 1' });
        assert.isTrue(isError);
        assert.include(content.map((block) => (block.type === 'text' ? block.text : '')).join('\n'), 'script command in the dictionary of Sketchbook');
    }),
);

it.effect('returns from a script still running once its application exits, naming the application', () =>
    Effect.gen(function* () {
        const entered = yield* Deferred.make<void>();
        const { call, list } = yield* targeted({ install: AutomationToolkit.layer(), client: { dictionary: () => Effect.succeed(Dictionary.present), execute: () => entered.pipe(Deferred.succeed<void>(undefined), Effect.andThen(Effect.never)) } });
        const stalled = yield* Effect.forkChild(call('execute_script', { code: 'loop()' }));
        yield* Deferred.await(entered);
        yield* list([]);
        const { early } = yield* stalled.pipe(Fiber.join, Effect.map(Struct.get('structuredContent')), Effect.flatMap(decodeEarly));
        assert.deepStrictEqual(early, { tool: 'execute_script', ended: { application: 'Sketchbook' } });
    }),
);

it.effect('returns the clipboard under the reference its locator takes in the target, the locator hidden', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly unknown[]>([]);
        const { call } = yield* targeted({ install: AutomationToolkit.layer(), client: { pasteboard: () => Effect.succeed(pasteboard), intern: (given) => Ref.update(requests, Array.append(given)).pipe(Effect.as([44])) } });
        const { structuredContent } = yield* call('clipboard', {});
        assert.deepStrictEqual(structuredContent, { clipboard: { ...Struct.pick(pasteboard, ['types', 'accessBehavior', 'content']), ref: 44 } });
        assert.deepStrictEqual(yield* Ref.get(requests), [{ instance: instance.instance, locators: ['clipboard'] }]);
    }),
);

it.effect('refuses a clipboard whose locator takes no reference in the target', () =>
    Effect.gen(function* () {
        const { call } = yield* targeted({ install: AutomationToolkit.layer(), client: { pasteboard: () => Effect.succeed(pasteboard), intern: () => Effect.succeed([]) } });
        const { isError, content } = yield* call('clipboard', {});
        assert.isTrue(isError);
        assert.include(content.map((block) => (block.type === 'text' ? block.text : '')).join('\n'), 'clipboard');
    }),
);
