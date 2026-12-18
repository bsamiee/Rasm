import { assert, it } from '@effect/vitest';
import { assertDefined, assertSome } from '@effect/vitest/utils';
import { InterfaceIndex } from '@rasm/automation-tools/handle/interface-index';
import { Act } from '@rasm/automation-tools/handlers/act';
import { View } from '@rasm/automation-tools/handlers/view';
import { Target } from '@rasm/automation-tools/target';
import { Tools } from '@rasm/automation-tools/tools';
import { Action } from '@rasm/macos-automation/action';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import type { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { Array, DateTime, Effect, Match, Number, Option, Ref, Result, Schema, Struct } from 'effect';
import { SyntheticApplication } from '#/synthetic-application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { container, control, entry, frame, installation, instance, open, remembered, target, window } = SyntheticApplication;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeAct = Schema.decodeUnknownEffect(Tools.act.parametersSchema);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('retains contact through a nonbatchable key and remaps recording step markers from each delivered batch', () =>
    Effect.gen(function* () {
        const batches = yield* Ref.make<readonly (readonly (typeof Action.Step.Type)[])[]>([]);
        const { run } = yield* open({
            client: {
                act: ({ steps, record }) =>
                    Ref.update(batches, (held) => [...held, steps]).pipe(
                        Effect.as({
                            outcomes: steps.map((_, index) => Result.succeed(Action.StepOutcome.make({ proof: (['delivered', 'posted', 'unchanged', 'accepted'] as const)[index] ?? 'unanswered' }))),
                            state: instance.state,
                            released: [],
                            ...(record !== undefined && { frames: Result.succeed([Struct.assign(frame, { markers: [{ _tag: 'step' as const, index: 0, at: DateTime.makeUnsafe(1234) }] })]) }),
                        }),
                    ),
            },
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const given = yield* decodeAct({ steps: [{ key: 'a', edge: 'down' }, { key: 'escape' }, { key: 'a', edge: 'up' }, { key: 'return' }, { key: 'b' }], record: true });
        const { value } = yield* run(Act.run(given));
        const sent = yield* Ref.get(batches);
        assert.deepStrictEqual(
            sent.map((steps) => steps.map((step) => (step._tag === 'key' ? step.key : undefined))),
            [['a', 'escape', 'a', 'return'], ['b']],
        );
        assert.deepStrictEqual(
            value.steps.map(({ index, outcome }) => [index, Result.map(outcome, ({ proof }) => proof)]),
            [
                [0, Result.succeed('delivered' as const)],
                [1, Result.succeed('posted' as const)],
                [2, Result.succeed('unchanged' as const)],
                [3, Result.succeed('accepted' as const)],
                [4, Result.succeed('delivered' as const)],
            ],
        );
        assert.deepStrictEqual(
            value.frames?.pipe(Result.map((frames) => frames.flatMap(({ markers }) => markers))),
            Result.succeed([
                { _tag: 'step' as const, index: 0, at: DateTime.makeUnsafe(1234) },
                { _tag: 'step' as const, index: 4, at: DateTime.makeUnsafe(1234) },
            ]),
        );
    }),
);

it.effect('forwards unseen numeric refs directly to act', () =>
    Effect.gen(function* () {
        const sent = yield* Ref.make<readonly unknown[]>([]);
        const { run } = yield* open({
            read: () => Effect.succeed({ sequence: 1, elements: [container(1, 'main', { title: 'Notes', children: [] })] }),
            client: { act: ({ steps }) => Ref.update(sent, (held) => [...held, steps]).pipe(Effect.as({ outcomes: steps.map(() => Result.succeed(Action.StepOutcome.make({ proof: 'value' }))), state: instance.state, released: [] })) },
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        const acted = yield* run(Act.run(yield* decodeAct({ steps: [{ at: 59, to: 'Hello' }] })));
        assert.strictEqual(acted.value.steps.length, 1);
        assert.deepStrictEqual(yield* Ref.get(sent), [[{ _tag: 'press', at: 59, to: 'Hello' }]]);
    }),
);

it.effect('scopes post-act refreshes without re-reading the full application', () =>
    Effect.gen(function* () {
        const scopes = yield* Ref.make<readonly (typeof Element.ReadScope.Type)[]>([]);
        const main = container(1, 'main', { title: 'Inbox', children: [] });
        const draft = container(2, 'draft', { title: 'New Message', children: [control(3, 'subject', { text: 'Subject', kind: 'text' })] });
        const { run } = yield* open({
            read: (scope) =>
                Ref.update(scopes, (held) => [...held, scope]).pipe(
                    Effect.as(
                        Match.value(scope).pipe(
                            Match.when({ _tag: 'container', ref: 2 }, () => ({ sequence: 2, elements: [draft] })),
                            Match.when({ _tag: 'application' }, () => ({ sequence: 1, elements: [main, draft] })),
                            Match.orElse(() => ({ sequence: 1, elements: [] })),
                        ),
                    ),
                ),
            client: { act: () => Effect.succeed({ outcomes: [Result.succeed(Action.StepOutcome.make({ proof: 'value' }))], state: instance.state, released: [] }) },
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        yield* run(InterfaceIndex.read(target));
        yield* Ref.set(scopes, []);
        yield* run(Act.run(yield* decodeAct({ steps: [{ at: 3, to: 'Hello' }] })));
        assert.deepStrictEqual(yield* Ref.get(scopes), [{ _tag: 'container', ref: 2 }]);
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
            client: { act: ({ steps }) => Ref.update(sent, (held) => [...held, steps]).pipe(Effect.as({ outcomes: steps.map(() => Result.succeed(Action.StepOutcome.make({ proof: 'accepted', route: { _tag: 'window', number: window.number } }))), state: instance.state, released: [] })) },
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        yield* run(InterfaceIndex.read(target));
        yield* run(Act.run(yield* decodeAct({ steps: [{ at: 2 }] })));
        yield* run(Act.run(yield* decodeAct({ steps: [{ at: 2, action: 'AXShowMenu' }] })));
        yield* run(Act.run(yield* decodeAct({ steps: [{ at: 3, action: 'AXShowMenu' }] })));
        assert.deepStrictEqual(yield* Ref.get(sent), [[{ _tag: 'press', at: 2, from: 'window' }], [{ _tag: 'press', at: 2, action: 'AXShowMenu' }], [{ _tag: 'press', at: 3, action: 'AXShowMenu' }]]);
        const afterExplicit = yield* run(InterfaceMap.Store.use(({ read }) => read(installation.identifier)));
        assert.deepStrictEqual(afterExplicit.value['en']?.route({ container: 'main', control: 'export' }), Option.none());
        yield* run(Act.run(yield* decodeAct({ steps: [{ at: 3 }] })));
        const afterImplicit = yield* run(InterfaceMap.Store.use(({ read }) => read(installation.identifier)));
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
        yield* run(InterfaceIndex.read(target));
        const { value } = yield* run(Act.run(yield* decodeAct({ steps: [{ at: 'Preferences > Apply' }, { key: 'a' }] })));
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
    { reply: 'draws', answer: Effect.succeed({ member: 'canvas', approximated: [] }), sent: [] as const, expected: Action.StepOutcome.make({ proof: 'accepted', route: Action.Route.cases.source.make({ member: 'canvas', approximated: [] }) }) },
    { reply: 'refuses', answer: Effect.fail(AutomationError.of({ _tag: 'NotOpen' }, 'canvas')), sent: [[{ _tag: 'pointer', pointer: [150, 320], path: [], modifiers: [], windows: [window.number] }]] as const, expected: Action.StepOutcome.make({ proof: 'delivered' }) },
])('hands a pointer on a linked canvas to its source, and presses the screen itself only where the source refuses: $reply', ({ answer, sent, expected }) =>
    Effect.gen(function* () {
        const [operated, acted] = yield* Effect.all([Ref.make(0), Ref.make<readonly (readonly (typeof Action.Step.Type)[])[]>([])]);
        const toolbar = InterfaceDescription.fromToolbar({
            current: Effect.succeed({ id: 'brush', label: 'Brush' }),
            listed: Effect.succeed([{ id: 'brush', label: 'Brush' }]),
            select: () => Effect.void,
            canvas: { view: Effect.succeedSome({ frame: window.frame, transform: [1, 0, 0, 1, 0, 0] }), apply: () => operated.pipe(Ref.update(Number.increment), Effect.andThen(answer)) },
        });
        const linked = Effect.provideService(InterfaceIndex.Source, () => Effect.succeedSome(toolbar));
        const { run } = yield* open({
            read: () => Effect.succeed({ sequence: 1, elements: [] }),
            client: { intern: ({ locators }) => Effect.succeed(locators.map((_, index) => 50 + index)), act: ({ steps }) => Ref.update(acted, Array.append(steps)).pipe(Effect.as({ outcomes: [Result.succeed(Action.StepOutcome.make({ proof: 'delivered' }))], state: instance.state, released: [] })) },
        });
        yield* run(Target.set({ row: installation, instance: instance.instance }));
        yield* run(View.emitFrames({ instance: instance.instance, state: instance.state, before: instance.state }, { _tag: 'windows', numbers: [window.number] }, [frame]));
        yield* run(linked(InterfaceIndex.read(target)));
        const { value } = yield* run(linked(Act.run(yield* decodeAct({ steps: [{ pointer: [25, 60] }] }))));
        assert.strictEqual(yield* Ref.get(operated), 1);
        assert.deepStrictEqual(yield* Ref.get(acted), sent);
        assert.deepStrictEqual(
            value.steps.map(({ outcome }) => outcome),
            [Result.succeed(expected)],
        );
    }),
);
