import { assert, it } from '@effect/vitest';
import { assertDefined, assertSome } from '@effect/vitest/utils';
import { ShownImages } from '@rasm/automation-tools/handle/shown-images';
import { act } from '@rasm/automation-tools/handlers/act';
import { Integration } from '@rasm/automation-tools/integration';
import { Target } from '@rasm/automation-tools/target';
import { Tools } from '@rasm/automation-tools/tools';
import { Action } from '@rasm/macos-automation/action';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { InterfaceMapStore } from '@rasm/macos-automation/interface/map-store.node';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { Array, DateTime, Effect, Number, Option, Ref, Result, Schema, Struct } from 'effect';
import { SyntheticApplication } from '#/synthetic-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeAct = Schema.decodeUnknownEffect(Tools.act.parametersSchema);

// --- [FIXTURES] ------------------------------------------------------------------------

const { container, control, entry, frame, installation, instance, open, remembered, target, window } = SyntheticApplication;
const canvasRefusal = AutomationError.of({ _tag: 'notOpen' }, 'canvas');

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { last: Action.StepOutcome.make({ proof: 'accepted' }), continues: true },
    { last: Action.StepOutcome.make({ proof: 'posted', inputDelivery: { posted: 2, processReceipt: false }, tried: [{ route: 'window', failure: AutomationError.of({ _tag: 'unansweredMayHaveRun' }, 'return') }] }), continues: false },
])('retains contact and sends the next batch only when the last response permits it', ({ last, continues }) =>
    Effect.gen(function* () {
        const batches = yield* Ref.make<readonly (readonly (typeof Action.Step.Type)[])[]>([]);
        const { run } = yield* open({
            client: {
                act: ({ steps, record }) =>
                    Ref.update(batches, Array.append(steps)).pipe(
                        Effect.as({
                            outcomes: steps.map((_, index) => Result.succeed(index === 3 ? last : Action.StepOutcome.make({ proof: (['delivered', 'posted', 'unchanged'] as const)[index] ?? 'unanswered' }))),
                            state: instance.state,
                            released: [],
                            ...(record !== undefined && { frames: Result.succeed([Struct.assign(frame, { markers: [{ _tag: 'step' as const, index: 0, at: DateTime.makeUnsafe(1234) }] })]) }),
                        }),
                    ),
            },
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const given = yield* decodeAct({ steps: [{ key: 'a', edge: 'down' }, { key: 'escape' }, { key: 'a', edge: 'up' }, { key: 'return' }, { key: 'b' }], record: true });
        const { value } = yield* run(act(given));
        const sent = yield* Ref.get(batches);
        assert.deepStrictEqual(
            sent.map((steps) => steps.map((step) => (step._tag === 'key' ? [step.key, step.edge] : step._tag))),
            [
                [
                    ['a', 'down'],
                    ['escape', undefined],
                    ['a', 'up'],
                    ['return', undefined],
                ],
                ...(continues ? [[['b', undefined]]] : []),
            ],
        );
        assert.deepStrictEqual(
            value.steps.map(({ index, outcome }) => [index, Result.map(outcome, ({ proof }) => proof)]),
            [[0, Result.succeed('delivered' as const)], [1, Result.succeed('posted' as const)], [2, Result.succeed('unchanged' as const)], [3, Result.succeed(last.proof)], ...(continues ? [[4, Result.succeed('delivered' as const)]] : [])],
        );
        assert.deepStrictEqual(
            value.frames.flatMap(({ markers }) => markers),
            [{ _tag: 'step' as const, index: 0, at: DateTime.makeUnsafe(1234) }, ...(continues ? [{ _tag: 'step' as const, index: 4, at: DateTime.makeUnsafe(1234) }] : [])],
        );
    }),
);

it.effect('keeps the files and frames of the batches that could be read beside the failure of the one that could not', () =>
    Effect.gen(function* () {
        const unreadable = AutomationError.of({ _tag: 'absent' }, 'saved file');
        const saved = new URL('file:///synthetic/saved.sketch');
        const replies = yield* Ref.make([
            { written: Result.fail(unreadable), frames: Result.succeed([frame]) },
            { written: Result.succeed([saved]), frames: Result.fail(canvasRefusal) },
        ]);
        const { run } = yield* open({ client: { act: ({ steps }) => Ref.modify(replies, ([reply, ...rest]) => [{ outcomes: steps.map(() => Result.succeed(Action.StepOutcome.make({ proof: 'delivered' }))), state: instance.state, released: [], ...reply }, rest]) } });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const { value } = yield* run(act(yield* decodeAct({ steps: [{ key: 'return' }, { key: 'a' }], record: true, observe: ['files'] })));
        assert.deepStrictEqual(value.written, [saved]);
        assert.strictEqual(value.frames.length, 1);
        assert.deepStrictEqual(value.unread, [unreadable, canvasRefusal]);
    }),
);

it.effect('forwards unseen numeric refs directly to act', () =>
    Effect.gen(function* () {
        const sent = yield* Ref.make<readonly unknown[]>([]);
        const { run } = yield* open({
            read: () => Effect.succeed({ sequence: 1, elements: [container(1, 'main', { title: 'Notes', children: [] })] }),
            client: { act: ({ steps }) => Ref.update(sent, Array.append(steps)).pipe(Effect.as({ outcomes: steps.map(() => Result.succeed(Action.StepOutcome.make({ proof: 'value' }))), state: instance.state, released: [] })) },
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const acted = yield* run(act(yield* decodeAct({ steps: [{ at: 59, to: 'Hello' }] })));
        assert.strictEqual(acted.value.steps.length, 1);
        assert.deepStrictEqual(yield* Ref.get(sent), [[{ _tag: 'press', at: 59, to: 'Hello' }]]);
    }),
);

it.effect('passes remembered route on implicit press, omits it on explicit action, and records proofs only for implicit presses', () =>
    Effect.gen(function* () {
        const sent = yield* Ref.make<readonly (readonly (typeof Action.Step.Type)[])[]>([]);
        const map = new InterfaceMap({ application: InterfaceMap.empty.application, containers: { main: entry('Canvas', { save: { ...remembered('Save'), route: { passed: 'window', failed: [] } }, export: remembered('Export') }) } });
        const main = container(1, 'main', { title: 'Canvas', children: [control(2, 'save', { text: 'Save' }), control(3, 'export', { text: 'Export' })] });
        const { run } = yield* open({
            map,
            read: (scope) => Effect.succeed({ sequence: 1, elements: scope._tag === 'application' ? [main] : [] }),
            client: { act: ({ steps }) => Ref.update(sent, Array.append(steps)).pipe(Effect.as({ outcomes: steps.map(() => Result.succeed(Action.StepOutcome.make({ proof: 'accepted', route: { _tag: 'window', number: window.number } }))), state: instance.state, released: [] })) },
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        yield* run(target.read());
        yield* run(act(yield* decodeAct({ steps: [{ at: 2 }] })));
        yield* run(act(yield* decodeAct({ steps: [{ at: 2, action: 'AXShowMenu' }] })));
        yield* run(act(yield* decodeAct({ steps: [{ at: 3, action: 'AXShowMenu' }] })));
        assert.deepStrictEqual(yield* Ref.get(sent), [[{ _tag: 'press', at: 2, from: 'window' }], [{ _tag: 'press', at: 2, action: 'AXShowMenu' }], [{ _tag: 'press', at: 3, action: 'AXShowMenu' }]]);
        const afterExplicit = yield* run(InterfaceMapStore.use(({ read }) => read(installation.identifier)));
        assert.deepStrictEqual(afterExplicit.value['en']?.route({ container: 'main', control: 'export' }), Option.none());
        yield* run(act(yield* decodeAct({ steps: [{ at: 3 }] })));
        const afterImplicit = yield* run(InterfaceMapStore.use(({ read }) => read(installation.identifier)));
        const afterImplicitEn = afterImplicit.value['en'];
        assertDefined(afterImplicitEn);
        assertSome(afterImplicitEn.route({ container: 'main', control: 'export' }), 'window');
    }),
);

it.effect('opens what hides a remembered control first, names the step that blocked it, and sends nothing after a step left unanswered', () =>
    Effect.gen(function* () {
        const batches = yield* Ref.make<readonly (readonly (typeof Action.Step.Type)[])[]>([]);
        const map = new InterfaceMap({ application: InterfaceMap.empty.application, containers: { main: entry('Canvas', { prefs: remembered('Preferences') }), prefs: entry('Preferences', { apply: remembered('Apply') }, { openers: [{ container: 'main', control: 'prefs' }] }) } });
        const main = container(1, 'main', { title: 'Canvas', children: [control(10, 'prefs', { text: 'Preferences' })] });
        const { run } = yield* open({
            map,
            read: (scope) => Effect.succeed({ sequence: 1, elements: scope._tag === 'application' ? [main] : [] }),
            client: {
                intern: ({ locators }) => Effect.succeed(locators.map((loc) => (loc === 'apply' ? 20 : 99))),
                act: ({ steps }) => Ref.update(batches, (held) => [...held, steps]).pipe(Effect.as({ outcomes: steps.map((_, index) => Result.succeed(Action.StepOutcome.make(index === 0 ? { proof: 'unanswered' } : { proof: 'skipped', blockedBy: 0 }))), state: instance.state, released: [] })),
            },
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        yield* run(target.read());
        const { value } = yield* run(act(yield* decodeAct({ steps: [{ at: 'Preferences > Apply' }, { key: 'a' }] })));
        assert.strictEqual((yield* Ref.get(batches)).length, 1);
        assert.deepStrictEqual(
            value.steps.map(({ index, opener, outcome }) => [index, opener, Result.map(outcome, ({ proof, blockedBy }) => [proof, blockedBy])]),
            [
                [0, true, Result.succeed(['unanswered' as const, undefined])],
                [0, false, Result.succeed(['skipped' as const, 0])],
            ],
        );
        assertDefined(value.pressure);
    }),
);

it.effect.each([
    { reply: 'draws', answer: Effect.succeed({ member: 'canvas', approximated: [] }), expected: Result.succeed(Action.StepOutcome.make({ proof: 'accepted', route: Action.Route.cases.source.make({ member: 'canvas', approximated: [] }) })) },
    { reply: 'refuses', answer: Effect.fail(canvasRefusal), expected: Result.fail(AutomationError.classify(canvasRefusal)) },
])('delivers a canvas pointer only once and returns the linked source’s outcome: $reply', ({ answer, expected }) =>
    Effect.gen(function* () {
        const [operated, acted] = yield* Effect.all([Ref.make(0), Ref.make<readonly (readonly (typeof Action.Step.Type)[])[]>([])]);
        const toolbar = InterfaceDescription.fromToolbar({
            current: Effect.succeed({ id: 'brush', label: 'Brush' }),
            listed: Effect.succeed([{ id: 'brush', label: 'Brush' }]),
            select: () => Effect.void,
            canvas: { view: Effect.succeedSome({ frame: window.frame, transform: [1, 0, 0, 1, 0, 0] }), apply: () => operated.pipe(Ref.update(Number.increment), Effect.andThen(answer)) },
        });
        const linked = Effect.provideService(Integration, { ...Integration.defaultValue(), source: () => Effect.succeedSome(toolbar) });
        const { run } = yield* open({
            read: () => Effect.succeed({ sequence: 1, elements: [] }),
            client: { intern: ({ locators }) => Effect.succeed(locators.map((_, index) => 50 + index)), act: ({ steps }) => Ref.update(acted, Array.append(steps)).pipe(Effect.as({ outcomes: [Result.succeed(Action.StepOutcome.make({ proof: 'delivered' }))], state: instance.state, released: [] })) },
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        yield* run(ShownImages.show({ _tag: 'windows', numbers: [window.number] }, [frame], { ...instance, before: instance.state }));
        yield* run(linked(target.read()));
        const { value } = yield* run(linked(act(yield* decodeAct({ steps: [{ pointer: [25, 60] }] }))));
        assert.strictEqual(yield* Ref.get(operated), 1);
        assert.deepStrictEqual(yield* Ref.get(acted), []);
        assert.deepStrictEqual(
            value.steps.map(({ outcome }) => outcome),
            [expected],
        );
    }),
);
