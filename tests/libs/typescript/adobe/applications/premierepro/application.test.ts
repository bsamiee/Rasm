import { assert } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { PremierePro } from '@rasm/premierepro/application';
import { SearchError } from '@rasm/search/errors';
import { Effect, Fiber, Option, Stream } from 'effect';
import { vi } from 'vitest';
import { FakePremierePro } from '#/fake-premiere-pro';

// --- [FIXTURES] ------------------------------------------------------------------------

const WRITTEN = { name: 'rendered.png', nativePath: '/plugin-temp/rendered.png' };

// --- [TESTS] ---------------------------------------------------------------------------

FakePremierePro.suite('PremierePro', (suite) => {
    suite.effect('answers a script returning a sequence with its guid', () => Effect.map(PremierePro.execute("(function () { return resolve('/project/sequence[1]'); })"), (answer) => assertSome(answer, { type: 'Sequence', specifier: '/project/sequence[@guid="b2"]', valid: true, name: 'Final' })));

    suite.effect(
        'finds no project and no sequences while none is open',
        Effect.fnUntraced(function* () {
            const { Project } = yield* FakePremierePro;
            vi.spyOn(Project, 'getActiveProject').mockResolvedValue(null);
            const { sequences, containment } = yield* PremierePro.snapshot;
            assert.isEmpty(sequences);
            const failed = yield* Effect.flip(containment.resolve(yield* Specifier.parse('/project')));
            assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Missing', 'project']);
        }),
    );

    suite.effect(
        'runs every action as one transaction under its label, and fails naming those the application declined',
        Effect.fnUntraced(function* () {
            const { project } = yield* FakePremierePro;
            const plan = (...names: readonly string[]) => names.map((name) => ({ subject: name, action: project.makeAction(name) }));
            const stale = plan('Stale');
            yield* PremierePro.commit('Add bins', () => plan('Audio', 'Video'));
            const failed = yield* Effect.flip(PremierePro.commit('Add stale bin', () => [...plan('Titles'), ...stale]));
            assert.deepStrictEqual(
                [project.bins, project.executed],
                [
                    ['Audio', 'Video', 'Titles'],
                    ['Add bins', 'Add stale bin'],
                ],
            );
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject, failed.cause], ['Refused', 'Add stale bin', { declined: ['Stale'] }]);
        }),
    );

    // --- [RENDERS]

    suite.effect(
        'exports the frame at the player position, in the size of its sequence, to the written file',
        Effect.fnUntraced(function* () {
            const {
                Exporter,
                sequences: [, final],
            } = yield* FakePremierePro;
            yield* PremierePro.render(yield* Specifier.parse('/project/sequence[@guid="b2"]'), WRITTEN);
            assert.deepStrictEqual(Exporter.exportSequenceFrame.mock.calls, [[final, { seconds: 5 }, 'rendered.png', '/plugin-temp/', 1080, 1920]]);
        }),
    );

    suite.effect(
        'refuses a project, which has no frame',
        Effect.fnUntraced(function* () {
            const { Exporter } = yield* FakePremierePro;
            const failed = yield* Effect.flip(PremierePro.render(yield* Specifier.parse('/project'), WRITTEN));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject, Exporter.exportSequenceFrame.mock.calls], ['Missing', 'sequence', []]);
        }),
    );

    suite.effect(
        'fails when the application answers that it exported nothing',
        Effect.fnUntraced(function* () {
            const { Exporter } = yield* FakePremierePro;
            Exporter.exportSequenceFrame.mockResolvedValue(false);
            const failed = yield* Effect.flip(PremierePro.render(yield* Specifier.parse('/project/sequence[0]'), WRITTEN));
            assert.instanceOf(failed, ObjectModelError);
            assert.strictEqual(failed.reason._tag, 'Refused');
        }),
    );

    suite.effect(
        'exports the marked range of a sequence to a file, or queues the whole of it in Media Encoder, and fails when the application refuses either',
        Effect.fnUntraced(function* () {
            const {
                manager,
                sequences: [, final],
            } = yield* FakePremierePro;
            const target = yield* Specifier.parse('/project/sequence[@guid="b2"]');
            yield* PremierePro.encode(target, WRITTEN, { preset: '/presets/h264.epr', area: 'IN_TO_OUT' });
            yield* PremierePro.encode(target, WRITTEN, { queued: true });
            assert.deepStrictEqual(manager.exportSequenceWithArea.mock.calls, [
                [final, 2, { outputFile: WRITTEN.nativePath, exportArea: 0, presetFile: '/presets/h264.epr' }],
                [final, 0, { outputFile: WRITTEN.nativePath, exportArea: 1 }],
            ]);
            manager.exportSequenceWithArea.mockResolvedValue(false);
            assert.include(yield* Effect.flip(PremierePro.encode(target, WRITTEN)), { _tag: 'ObjectModelError', subject: 'export of sequence Final to /plugin-temp/rendered.png' });
        }),
    );

    suite.effect(
        'writes the timeline of a sequence in the format asked for',
        Effect.fnUntraced(function* () {
            const {
                ProjectConverter,
                sequences: [assembly],
            } = yield* FakePremierePro;
            const target = yield* Specifier.parse('/project/sequence[0]');
            yield* PremierePro.exportTimeline(target, { nativePath: '/cut.otio' });
            yield* PremierePro.exportTimeline(target, { nativePath: '/cut.xml' }, 'FinalCutProXML');
            assert.deepStrictEqual(ProjectConverter.exportAsOpenTimelineIO.mock.calls, [[assembly, '/cut.otio', true]]);
            assert.deepStrictEqual(ProjectConverter.exportAsFinalCutProXML.mock.calls, [[assembly, '/cut.xml', true]]);
        }),
    );

    // --- [EVENTS]

    suite.effect(
        'reports every project and sequence event by its name, then stops listening',
        Effect.fnUntraced(function* () {
            const { emitter, Constants } = yield* FakePremierePro;
            const names = [...Object.values(Constants.ProjectEvent), Constants.SequenceEvent.ACTIVATED, Constants.SequenceEvent.CLOSED];
            const reported = yield* PremierePro.events.pipe(Stream.take(names.length), Stream.runCollect, Effect.forkScoped);
            yield* emitter.ready;
            names.forEach((name) => {
                emitter.dispatchEvent(new Event(name));
            });
            assert.sameDeepMembers(
                yield* Fiber.join(reported),
                names.map((name) => ({ name, target: Option.none(), detail: Option.none() })),
            );
            assert.strictEqual(emitter.listenerCount(), 0);
        }),
    );

    suite.effect(
        'reports an event of one object to its listener alone, and stops listening to it',
        Effect.fnUntraced(function* () {
            const [
                {
                    emitter,
                    sequences: [, { events }],
                },
                { Constants },
                final,
            ] = yield* Effect.all([FakePremierePro, PremierePro, Effect.flatMap(Specifier.parse('/project/sequence[1]'), PremierePro.sequence)]);
            const name = Constants.SequenceEvent.SELECTION_CHANGED;
            const reported = yield* PremierePro.listen([name], final).pipe(Stream.take(1), Stream.runCollect, Effect.forkScoped);
            yield* events.ready;
            assert.strictEqual(emitter.listenerCount(), 0);
            events.dispatchEvent(new Event(`${name}`));
            assert.deepStrictEqual(
                (yield* Fiber.join(reported)).map((each) => each.name),
                [name],
            );
            assert.strictEqual(events.listenerCount(), 0);
        }),
    );

    suite.effect(
        'removes the listeners already added when the application refuses another',
        Effect.fnUntraced(function* () {
            const { emitter, EventManager, Constants } = yield* FakePremierePro;
            const add = EventManager.addGlobalEventListener;
            const cause = new Error('closed host');
            const refuse = vi.fn<(name: string, listener: EventListener) => void>().mockThrow(cause);
            vi.spyOn(EventManager, 'addGlobalEventListener').mockImplementation((name, listener) => (name === Constants.SequenceEvent.ACTIVATED ? refuse : add)(name, listener));
            const failed = yield* PremierePro.events.pipe(Stream.runHead, Effect.flip);
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.cause], ['Refused', cause]);
            assert.include(failed.subject, Constants.SequenceEvent.ACTIVATED);
            assert.strictEqual(emitter.listenerCount(), 0);
        }),
    );
});
