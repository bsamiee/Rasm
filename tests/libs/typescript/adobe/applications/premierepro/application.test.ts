import type { AAFExportOptions } from '@adobe/premierepro';
import { assert } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { PremierePro } from '@rasm/premierepro/application';
import { SearchError } from '@rasm/search/errors';
import { premiereProContract } from '@rasm/testing-adobe/contracts/premiere-pro';
import { fakeHostObject } from '@rasm/testing-adobe/fake-host-object';
import { Effect, Fiber, Option, Stream } from 'effect';
import { vi } from 'vitest';
import { FakePremierePro } from '#/fake-premiere-pro';

// --- [FIXTURES] ------------------------------------------------------------------------

const FINAL = Specifier.parse('/project/sequence[@guid="b2"]');
const OUTPUT_FILE = { name: 'output', nativePath: '/plugin-temp/output' };

const plan = (project: Pick<FakePremierePro['Service']['project'], 'makeAction'>, ...names: readonly string[]) => names.map((name) => ({ subject: name, action: project.makeAction(name) }));

// --- [TESTS] ---------------------------------------------------------------------------

FakePremierePro.suite('PremierePro', (suite) => {
    // --- [OBJECTS]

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
        'names a sequence of any open project by an address that finds it again once another project is active',
        Effect.fnUntraced(function* () {
            const { Project, sequences, other } = yield* FakePremierePro;
            const { containment } = yield* PremierePro.snapshot;
            const allSequences = [...sequences, ...other.sequences];
            const addresses = allSequences.map((sequence) => Option.match(containment.reference(sequence), { onNone: () => '', onSome: ({ specifier }) => specifier }));
            vi.spyOn(Project, 'getActiveProject').mockResolvedValue(other);
            const resolvedSequences = yield* Effect.forEach(addresses, (address) => Effect.flatMap(Specifier.parse(address), PremierePro.resolveSequence));
            assert.deepStrictEqual(
                resolvedSequences.map(({ name }) => name),
                ['Assembly', 'Final', 'Teaser'],
            );
        }),
    );

    // --- [EXECUTION]

    suite.effect('answers a script returning a sequence with its guid', () => Effect.map(PremierePro.execute("(function () { return resolve('/project/sequence[1]'); })"), (answer) => assertSome(answer, { type: 'Sequence', specifier: '/project/sequence[@guid="b2"]', valid: true, name: 'Final' })));

    suite.effect(
        'runs every action as one transaction under its label, and fails naming those the application declined',
        Effect.fnUntraced(function* () {
            const { project } = yield* FakePremierePro;
            const stale = plan(project, 'Stale');
            yield* PremierePro.commit('Add bins', () => plan(project, 'Audio', 'Video'));
            const failed = yield* Effect.flip(PremierePro.commit('Add stale bin', () => [...plan(project, 'Titles'), ...stale]));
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

    suite.effect(
        'names every action when the application refuses the whole transaction',
        Effect.fnUntraced(function* () {
            const { project } = yield* FakePremierePro;
            vi.spyOn(project, 'executeTransaction').mockReturnValue(false);
            const failed = yield* Effect.flip(PremierePro.commit('Add bins', () => plan(project, 'Audio', 'Video')));
            assert.deepStrictEqual([failed.reason._tag, failed.subject, failed.cause], ['Refused', 'Add bins', { declined: ['Audio', 'Video'] }]);
        }),
    );

    suite.effect(
        'edits another open project under the lock of that project',
        Effect.fnUntraced(function* () {
            const { project, other } = yield* FakePremierePro;
            const [, opened] = yield* PremierePro.useSync(({ Project }) => Project.getOpenProjects());
            yield* PremierePro.commit('Add bin', () => plan(other, 'Audio'), { project: opened });
            assert.deepStrictEqual([project.executed, other.bins], [[], ['Audio']]);
        }),
    );

    suite.effect(
        'refuses to edit while no project is open',
        Effect.fnUntraced(function* () {
            const { Project } = yield* FakePremierePro;
            vi.spyOn(Project, 'getActiveProject').mockResolvedValue(null);
            const failed = yield* Effect.flip(PremierePro.commit('Add bin', () => assert.fail('planned without a project')));
            assert.deepStrictEqual([failed.reason._tag, failed.subject], ['Missing', 'active project']);
        }),
    );

    // --- [FILES]

    suite.effect.each([
        { system: 'macOS', nativePath: '/plugin-temp/still.png', options: {}, width: 1080, height: 1920 },
        { system: 'Windows', nativePath: String.raw`C:\Temp\still.png`, options: {}, width: 1080, height: 1920 },
        { system: 'macOS', nativePath: '/plugin-temp/still.png', options: { width: 270 }, width: 270, height: 480 },
        { system: 'macOS', nativePath: '/plugin-temp/still.png', options: { height: 640 }, width: 360, height: 640 },
        { system: 'macOS', nativePath: '/plugin-temp/still.png', options: { width: 500, height: 500 }, width: 500, height: 500 },
    ])(
        'renders the frame at the player position to $nativePath of $system, $options as $width by $height',
        Effect.fnUntraced(function* ({ nativePath, options, width, height }) {
            const { files } = yield* FakePremierePro;
            yield* PremierePro.render(yield* FINAL, { name: 'still.png', nativePath }, options);
            assert.deepStrictEqual([...files], [[nativePath, { sequence: 'Final', seconds: 5, width, height }]]);
        }),
    );

    suite.effect(
        'refuses a project, which has no frame',
        Effect.fnUntraced(function* () {
            const { files } = yield* FakePremierePro;
            const failed = yield* Effect.flip(PremierePro.render(yield* Specifier.parse('/project'), OUTPUT_FILE));
            assert.instanceOf(failed, SearchError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject, files.size], ['Missing', 'sequence', 0]);
        }),
    );

    suite.effect(
        'exports the marked range of a sequence to a file, or queues the whole of it in Media Encoder',
        Effect.fnUntraced(function* () {
            const { files } = yield* FakePremierePro;
            yield* PremierePro.exportSequence(yield* FINAL, { nativePath: '/range.mp4' }, { preset: '/presets/h264.epr', area: 'IN_TO_OUT' });
            yield* PremierePro.exportSequence(yield* FINAL, { nativePath: '/whole.mp4' }, { type: 'QUEUE_TO_AME' });
            assert.deepStrictEqual(Object.fromEntries(files), { '/range.mp4': { sequence: 'Final', type: 2, exportArea: 0, presetFile: '/presets/h264.epr' }, '/whole.mp4': { sequence: 'Final', type: 0, exportArea: 1 } });
        }),
    );

    suite.effect.each([
        { subject: 'exportSequenceFrame of sequence Final', write: PremierePro.render },
        { subject: 'export of sequence Final', write: PremierePro.exportSequence },
        { subject: 'OpenTimelineIO of sequence Final', write: PremierePro.exportTimeline },
        { subject: 'FinalCutProXML of sequence Final', write: (target: Specifier, file: typeof OUTPUT_FILE) => PremierePro.exportTimeline(target, file, 'FinalCutProXML') },
        { subject: 'AAF of sequence Final', write: (target: Specifier, file: typeof OUTPUT_FILE) => PremierePro.exportTimeline(target, file, fakeHostObject<AAFExportOptions>({})) },
    ])(
        'fails as $subject when the application answers that it wrote nothing',
        Effect.fnUntraced(function* ({ subject, write }) {
            const { files } = yield* FakePremierePro;
            yield* write(yield* FINAL, OUTPUT_FILE);
            const failed = yield* Effect.flip(write(yield* FINAL, { ...OUTPUT_FILE, nativePath: `/locked/${OUTPUT_FILE.name}` }));
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason._tag, failed.subject, [...files.keys()]], ['Refused', `${subject} to /locked/${OUTPUT_FILE.name}`, [OUTPUT_FILE.nativePath]]);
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
            ] = yield* Effect.all([FakePremierePro, PremierePro, Effect.flatMap(FINAL, PremierePro.resolveSequence)]);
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

premiereProContract.onFake(FakePremierePro.layer, { execute: PremierePro.execute, state: FakePremierePro.useSync(({ sequences: [, sequence] }) => ({ project: 'edit', sequence: sequence.guid.toString() })) });
