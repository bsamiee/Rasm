import { assert, it } from '@effect/vitest';
import { InterfaceIndex } from '@rasm/automation-tools/handle/interface-index';
import { Act } from '@rasm/automation-tools/handlers/act';
import { Target } from '@rasm/automation-tools/target';
import { Tools } from '@rasm/automation-tools/tools';
import { Action } from '@rasm/macos-automation/action';
import { Capture } from '@rasm/macos-automation/capture';
import type { Element } from '@rasm/macos-automation/interface/element';
import { DateTime, Effect, Match, Ref, Result, Schema, Struct } from 'effect';
import { Fixtures } from '#/synthetic-application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { container, control, fixture, live, row, tree, window } = Fixtures;

const frame = Capture.Frame.make({ png: Uint8Array.of(137, 80, 78, 71), width: 120, height: 80, frame: window.frame, windows: [window.number], backingStore: true });
const target = { row, live };

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeAct = Schema.decodeUnknownEffect(Tools.act.parametersSchema);

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('retains contact through a nonbatchable key and remaps recording step markers from each delivered batch', () =>
    Effect.gen(function* () {
        const batches = yield* Ref.make<readonly (readonly (typeof Action.Step.Type)[])[]>([]);
        const { run } = yield* fixture({
            client: {
                act: ({ steps, record }) =>
                    Ref.update(batches, (held) => [...held, steps]).pipe(
                        Effect.as({
                            outcomes: steps.map((_, index) => Result.succeed(Action.StepOutcome.make({ proof: (['delivered', 'posted', 'unchanged', 'accepted'] as const)[index] ?? 'unanswered' }))),
                            state: live.state,
                            released: [],
                            ...(record !== undefined && { frames: Result.succeed([Struct.assign(frame, { markers: [{ _tag: 'step' as const, index: 0, at: DateTime.makeUnsafe(1234) }] })]) }),
                        }),
                    ),
            },
        });
        yield* run(Target.set({ row, instance: live.instance }));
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
        const { run } = yield* fixture({
            read: () => Effect.succeed(tree(1, [container(1, 'main', { title: 'Notes', children: [] })])),
            client: { act: ({ steps }) => Ref.update(sent, (held) => [...held, steps]).pipe(Effect.as({ outcomes: steps.map(() => Result.succeed(Action.StepOutcome.make({ proof: 'value' }))), state: live.state, released: [] })) },
        });
        yield* run(Target.set({ row, instance: live.instance }));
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
        const { run } = yield* fixture({
            read: (scope) =>
                Ref.update(scopes, (held) => [...held, scope]).pipe(
                    Effect.as(
                        Match.value(scope).pipe(
                            Match.when({ _tag: 'container', ref: 2 }, () => tree(2, [draft])),
                            Match.when({ _tag: 'application' }, () => tree(1, [main, draft])),
                            Match.orElse(() => tree(1, [])),
                        ),
                    ),
                ),
            client: { act: () => Effect.succeed({ outcomes: [Result.succeed(Action.StepOutcome.make({ proof: 'value' }))], state: live.state, released: [] }) },
        });
        yield* run(Target.set({ row, instance: live.instance }));
        yield* run(InterfaceIndex.read(target));
        yield* Ref.set(scopes, []);
        yield* run(Act.run(yield* decodeAct({ steps: [{ at: 3, to: 'Hello' }] })));
        assert.deepStrictEqual(yield* Ref.get(scopes), [{ _tag: 'container', ref: 2 }]);
    }),
);
