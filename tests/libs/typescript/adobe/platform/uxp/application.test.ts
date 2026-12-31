import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { preserveProperties } from '@rasm/object-model/preserve-properties';
import { Specifier } from '@rasm/object-model/specifier';
import { UxpApplication } from '@rasm/uxp/application';
import { UxpHost } from '@rasm/uxp/host';
import { Context, Deferred, Effect, Fiber, FileSystem, Layer, MutableRef, Option, Ref } from 'effect';
import { TestClock } from 'effect/testing';
import sharp from 'sharp';
import { fakeUxpRuntime } from '#/fake-uxp-runtime';

// --- [FIXTURES] ------------------------------------------------------------------------

const recordSteps = Effect.sync(() => {
    const log = MutableRef.make<readonly unknown[]>([]);
    const write = (entry: unknown) => {
        MutableRef.update(log, (entries) => [...entries, entry]);
    };
    return {
        write,
        note: (entry: unknown) => Effect.sync(() => write(entry)),
        entries: Effect.sync(() => MutableRef.get(log)),
        step: (run: () => void) => {
            write('open');
            try {
                run();
            } finally {
                write('close');
            }
        },
    };
});

const samplePng = Effect.promise(() =>
    sharp({ create: { width: 5, height: 3, channels: 4, background: { r: 34, g: 56, b: 78, alpha: 1 } } })
        .png()
        .toBuffer(),
);

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('UxpApplication', (suite) => {
    // --- [CAPTURE]

    suite.effect(
        'answers the bytes and the size of the PNG a host writes, and deletes its file',
        Effect.fnUntraced(function* () {
            const [{ temporary }, files, png] = yield* Effect.all([fakeUxpRuntime(), FileSystem.FileSystem, samplePng]);
            const capture = yield* UxpApplication.capture(({ nativePath }) => files.writeFile(nativePath, png)).pipe(Effect.provide(UxpHost.layer));
            assert.deepStrictEqual(capture, { image: new Uint8Array(png), width: 5, height: 3 });
            assert.isEmpty(yield* Effect.promise(temporary));
        }),
    );

    suite.effect.each([
        { content: 'no byte', bytes: new Uint8Array() },
        { content: 'another format', bytes: new TextEncoder().encode('GIF89a, longer than the header of a PNG file') },
    ])(
        'refuses a render of $content, and deletes its file',
        Effect.fnUntraced(function* ({ bytes }) {
            const [{ temporary }, files] = yield* Effect.all([fakeUxpRuntime(), FileSystem.FileSystem]);
            const refusal = yield* UxpApplication.capture(({ nativePath }) => files.writeFile(nativePath, bytes)).pipe(Effect.provide(UxpHost.layer), Effect.flip);
            assert.instanceOf(refusal, ObjectModelError);
            assert.strictEqual(refusal.reason._tag, 'Refused');
            assert.isEmpty(yield* Effect.promise(temporary));
        }),
    );

    suite.effect(
        'fails with the failure of the host that writes, and deletes its file',
        Effect.fnUntraced(function* () {
            const { temporary } = yield* fakeUxpRuntime();
            assert.strictEqual(yield* UxpApplication.capture(() => Effect.fail('cancelled')).pipe(Effect.provide(UxpHost.layer), Effect.flip), 'cancelled');
            assert.isEmpty(yield* Effect.promise(temporary));
        }),
    );

    // --- [COMMIT]

    suite.effect(
        'runs a body inside its step and answers the value of the body',
        Effect.fnUntraced(function* () {
            const { note, entries, step } = yield* recordSteps;
            assert.strictEqual(yield* UxpApplication.commit('Rename', step, Effect.as(note('edit'), 7)), 7);
            assert.deepStrictEqual(yield* entries, ['open', 'edit', 'close']);
        }),
    );

    suite.effect(
        'answers the failure of a body, which the step sees as a throw',
        Effect.fnUntraced(function* () {
            const { note, entries, step, write } = yield* recordSteps;
            const recordThrow = (run: () => void) => {
                try {
                    step(run);
                } catch (error) {
                    write({ threw: error });
                }
            };
            assert.strictEqual(yield* Effect.flip(UxpApplication.commit('Rename', recordThrow, Effect.andThen(note('edit'), Effect.fail('locked')))), 'locked');
            assert.deepStrictEqual(yield* entries, ['open', 'edit', 'close', { threw: 'locked' }]);
        }),
    );

    suite.effect(
        'refuses a body that awaits, finalizes it inside the step, and runs nothing after its wait',
        Effect.fnUntraced(function* () {
            const [{ note, entries, step }, load] = yield* Effect.all([recordSteps, Deferred.make<void>()]);
            const refusal = yield* Effect.flip(UxpApplication.commit('Rename', step, note('before').pipe(Effect.andThen(Deferred.await(load)), Effect.andThen(note('after')), Effect.ensuring(note('finalized')))));
            assert.deepStrictEqual([refusal.reason, refusal.subject], [{ _tag: 'Invalid' }, 'Rename']);
            yield* Deferred.succeed(load, undefined);
            yield* TestClock.withLive(Effect.sleep('5 millis'));
            assert.deepStrictEqual(yield* entries, ['open', 'before', 'finalized', 'close']);
        }),
    );

    suite.effect.each([
        {
            host: 'throws before it runs the body',
            step: () => {
                throw new Error('modal dialog is open');
            },
        },
        { host: 'returns without running the body', step: () => undefined },
    ])(
        'refuses where the host $host',
        Effect.fnUntraced(function* ({ step }) {
            const refusal = yield* Effect.flip(UxpApplication.commit('Rename', step, Effect.void));
            assert.deepStrictEqual([refusal.reason, refusal.subject], [{ _tag: 'Refused' }, 'Rename']);
        }),
    );

    // --- [CONTRACT]

    suite.effect(
        'answers the bundle of the host path as an escaped folder URL, and states no script or render an application leaves out',
        Effect.fnUntraced(function* () {
            yield* fakeUxpRuntime();
            const { bundle, execute, render } = yield* Layer.build(UxpApplication.layer({}).pipe(Layer.provide(UxpHost.layer))).pipe(Effect.map(Context.get(UxpApplication)));
            assert.strictEqual(String(yield* bundle), 'file:///Applications/Adobe%20Photoshop%202026/Adobe%20Photoshop.app/');
            assert.deepStrictEqual([execute, render], [Option.none(), Option.none()]);
        }),
    );

    suite.effect(
        'renders an object through the call the application states',
        Effect.fnUntraced(function* () {
            const [, files, png, target] = yield* Effect.all([fakeUxpRuntime(), FileSystem.FileSystem, samplePng, Specifier.parse('/document[0]')]);
            const paths = yield* Ref.make<readonly string[]>([]);
            const { render } = yield* Layer.build(UxpApplication.layer({ render: ({ path }, { nativePath }) => Effect.andThen(Ref.set(paths, [path]), files.writeFile(nativePath, png)) }).pipe(Layer.provide(UxpHost.layer))).pipe(Effect.map(Context.get(UxpApplication)));
            const { width, height } = yield* Effect.flatMap(Effect.fromOption(render), (run) => run(target));
            assert.deepStrictEqual([width, height, yield* Ref.get(paths)], [5, 3, ['/document[0]']]);
        }),
    );

    suite.effect(
        'gives the application to one caller at a time with its dialogs off, again to a caller that holds it, and restores the dialogs last',
        Effect.fnUntraced(function* () {
            yield* fakeUxpRuntime();
            const host = { level: 'interactive' };
            const [acquisition, release] = yield* Effect.all([Deferred.make<void>(), Deferred.make<void>()]);
            const { exclusive } = yield* Layer.build(UxpApplication.layer({ suppressDialogs: preserveProperties(host, { level: 'silent' }) }).pipe(Layer.provide(UxpHost.layer))).pipe(Effect.map(Context.get(UxpApplication)));
            const { note, entries } = yield* recordSteps;
            const panel = exclusive.pipe(Effect.andThen(exclusive.pipe(Effect.scoped)), Effect.andThen(Effect.suspend(() => note(`panel ${host.level}`))), Effect.andThen(Deferred.succeed(acquisition, undefined)), Effect.andThen(Deferred.await(release)), Effect.scoped);
            const panelFiber = yield* Effect.forkChild(panel);
            yield* Deferred.await(acquisition);
            const scriptFiber = yield* exclusive.pipe(Effect.andThen(Effect.suspend(() => note(`script ${host.level}`))), Effect.scoped, Effect.forkChild);
            yield* TestClock.withLive(Effect.sleep('5 millis'));
            assert.deepStrictEqual(yield* entries, ['panel silent']);
            yield* Deferred.succeed(release, undefined);
            yield* Effect.all([Fiber.join(panelFiber), Fiber.join(scriptFiber)]);
            assert.deepStrictEqual([yield* entries, host.level], [['panel silent', 'script silent'], 'interactive']);
        }),
    );
});
