import { lstatSync, readFileSync, writeFileSync } from 'node:fs';
import { rm } from 'node:fs/promises';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { hostRequire } from '@rasm/testing/adobe/host-require';
import { hostValue } from '@rasm/testing/adobe/host-value';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { UxpHost } from '@rasm/uxp/host';
import type { File } from 'adobe:uxp';
import { Effect, FileSystem, Option, Path, Schema, Stream } from 'effect';
import sharp from 'sharp';
import { vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

type Uxp = UxpHost['Service']['uxp'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const hosted = (stated: { readonly temporary?: string; readonly statFailure?: unknown }) =>
    Effect.provideService(
        UxpHost,
        UxpHost.of({
            fs: hostValue<UxpHost['Service']['fs']>({ lstatSync: 'statFailure' in stated ? vi.fn<() => never>().mockThrow(stated.statFailure) : lstatSync, readFileSync }),
            uxp: hostValue<Uxp>({
                host: hostValue<Uxp['host'] & { readonly applicationPath: string }>({ applicationPath: '/Applications/Adobe Photoshop 2026/Adobe Photoshop.app' }),
                ...Option.match(Option.fromNullishOr(stated.temporary), {
                    onNone: () => ({}),
                    onSome: (root) => ({
                        storage: hostValue<Uxp['storage']>({
                            localFileSystem: hostValue<Uxp['storage']['localFileSystem']>({
                                getTemporaryFolder: () =>
                                    Promise.resolve(
                                        hostValue<Awaited<ReturnType<Uxp['storage']['localFileSystem']['getTemporaryFolder']>>>({
                                            nativePath: root,
                                            createFile: (name: string) => {
                                                const nativePath = `${root}/${name}`;
                                                writeFileSync(nativePath, new Uint8Array());
                                                return Promise.resolve(hostValue<File>({ nativePath, delete: () => rm(nativePath).then(() => 0) }));
                                            },
                                        }),
                                    ),
                            }),
                        }),
                    }),
                }),
            }),
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(layer)('UxpHost', (suite) => {
    suite.effect(
        'names the body line an error was built on when the body read its stack before throwing',
        Effect.fnUntraced(function* () {
            const failed = yield* Effect.flip(UxpHost.execute(new Containment({}, {}), "(function body() {\n    const first = 1;\n    const error = new Error('early ' + first);\n    void error.stack;\n    throw error;\n})"));
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.reason, failed.subject], [{ _tag: 'Thrown', line: Option.some(3) }, 'early 1']);
        }),
    );

    suite.effect(
        'decodes the host module require resolves by name through the given schema, and refuses a name it resolves none for',
        Effect.fnUntraced(function* () {
            vi.stubGlobal('require', hostRequire({ indesign: { app: { version: '21.2' } } }));
            const [loaded, refused] = yield* Effect.all([UxpHost.require('indesign', Schema.Struct({ app: Schema.Struct({ version: Schema.String }) })), Effect.flip(UxpHost.require('photoshop', Schema.String))]);
            assert.instanceOf(refused, ObjectModelError);
            assert.deepStrictEqual([loaded, refused.reason], [{ app: { version: '21.2' } }, { _tag: 'Refused' }]);
        }),
    );

    suite.effect(
        'streams the arguments of each host listener call and removes the listener it added once the stream ends',
        Effect.fnUntraced(function* () {
            const added = new Set<(...args: readonly [number, string]) => void>();
            const heard = yield* UxpHost.listen<readonly [number, string]>('suite updates', {
                add: (listener) => {
                    added.add(listener);
                    listener(3, 'three');
                    listener(5, 'five');
                },
                remove: (listener) => added.delete(listener),
            }).pipe(Stream.take(2), Stream.runCollect);
            assert.deepStrictEqual(heard, [
                [3, 'three'],
                [5, 'five'],
            ]);
            assert.strictEqual(added.size, 0);
        }),
    );

    suite.effect(
        'expresses the host application path as an escaped directory file URL',
        Effect.fnUntraced(function* () {
            const application = yield* UxpHost.application.pipe(hosted({}));
            assert.strictEqual(application.href, 'file:///Applications/Adobe%20Photoshop%202026/Adobe%20Photoshop.app/');
        }),
    );

    suite.effect.each([
        { stat: 'answers a present path', found: true },
        { stat: 'answers the UXP missing-file code -2', found: false },
    ])(
        'reads a path as existing $found when its stat $stat',
        Effect.fnUntraced(function* ({ found }) {
            const path = yield* Path.Path;
            const root = yield* temporaryFolder({ present: '' });
            assert.strictEqual(yield* UxpHost.exists(path.join(root, 'present')).pipe(hosted(found ? {} : { statFailure: -2 })), found);
        }),
    );

    suite.effect(
        'keeps a stat failure other than a missing file as a refusal carrying its cause',
        Effect.fnUntraced(function* () {
            const denied = new Error('permission denied');
            const failure = yield* Effect.flip(UxpHost.exists('/Applications').pipe(hosted({ statFailure: denied })));
            assert.deepStrictEqual([failure.reason, failure.cause], [{ _tag: 'Refused' }, denied]);
        }),
    );

    suite.effect(
        'refuses evaluated code that is no body function, and restores the stack hook',
        Effect.fnUntraced(function* () {
            const original: unknown = Reflect.get(Error, 'prepareStackTrace');
            const invalid = yield* Effect.flip(UxpHost.evaluate({}, '42').pipe(Effect.scoped));
            assert.deepStrictEqual([invalid.reason, Reflect.get(Error, 'prepareStackTrace')], [{ _tag: 'Invalid' }, original]);
        }),
    );

    suite.effect(
        'runs an async body under the step wrapper, resolves object specifiers, and encodes undefined fields and non-finite numbers',
        Effect.fnUntraced(function* () {
            const root = { document: { title: 'Plan' } };
            const result = yield* UxpHost.execute(new Containment(root, {}), "(async function () { return { title: resolve('/document').title, pages: [undefined, Infinity], missing: undefined }; })", (run) => UxpHost.preserve(root.document, { title: 'During' }).pipe(Effect.andThen(run), Effect.scoped));
            assert.deepStrictEqual(result, Option.some({ title: 'During', pages: [null, null] }));
            assert.strictEqual(root.document.title, 'Plan');
        }),
    );

    suite.effect(
        'encodes an object resolved from containment as a portable reference',
        Effect.fnUntraced(function* () {
            const root = { document: { typename: 'Document', name: 'Plan' } };
            const containment = new Containment(root, { document: Containment.kind({ property: (owner: typeof root) => owner.document }) });
            assert.deepStrictEqual(yield* UxpHost.execute(containment, "(function () { return resolve('/document'); })"), Option.some({ type: 'Document', specifier: '/document', name: 'Plan', valid: true }));
        }),
    );

    suite.effect.each([
        { outcome: 'a circular result', body: '(function () { const self = {}; self.link = self; return self; })', reason: { _tag: 'Refused' } },
        { outcome: 'an asynchronous rejection', body: "(async function body() {\n await Promise.resolve();\n throw new Error('late');\n})", reason: { _tag: 'Thrown', line: Option.some(3) } },
    ] as const)(
        'answers $outcome as $reason',
        Effect.fnUntraced(function* ({ body, reason }) {
            assert.deepStrictEqual((yield* Effect.flip(UxpHost.execute(new Containment({}, {}), body))).reason, reason);
        }),
    );

    suite.effect(
        'encodes a return of undefined as an absent result, not null',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* UxpHost.execute(new Containment({}, {}), '(function () {})'), Option.none());
        }),
    );

    suite.effect(
        'holds replaced preferences inside the scope and restores them when the body fails',
        Effect.fnUntraced(function* () {
            const preferences = { level: 'interactive', visible: true };
            const held = vi.fn<(during: object) => void>();
            const failed = yield* Effect.flip(UxpHost.preserve(preferences, { level: 'silent' }).pipe(Effect.andThen(Effect.sync(() => held({ ...preferences }))), Effect.andThen(Effect.fail('cancelled')), Effect.scoped));
            assert.deepStrictEqual([failed, held.mock.calls, preferences], ['cancelled', [[{ level: 'silent', visible: true }]], { level: 'interactive', visible: true }]);
        }),
    );

    suite.effect(
        'rolls back preferences changed before a later setter refuses the replacement',
        Effect.fnUntraced(function* () {
            const preferences = {
                level: 'interactive',
                get visible() {
                    return true;
                },
                set visible(next: boolean) {
                    Option.liftPredicate(next, Boolean).pipe(Option.getOrThrowWith(() => new Error('locked')));
                },
            };
            const failed = yield* Effect.flip(UxpHost.preserve(preferences, { level: 'silent', visible: false }).pipe(Effect.scoped));
            assert.deepStrictEqual([failed.reason, preferences.level], [{ _tag: 'Refused' }, 'interactive']);
        }),
    );

    suite.effect(
        'answers the bytes and dimensions of a written render, deleting its temporary file',
        Effect.fnUntraced(function* () {
            const [fs, temporary] = yield* Effect.all([FileSystem.FileSystem, temporaryFolder({})]);
            const image = yield* Effect.promise(() =>
                sharp({ create: { width: 5, height: 3, channels: 4, background: { r: 34, g: 56, b: 78, alpha: 1 } } })
                    .png()
                    .toBuffer(),
            );
            const rendered = yield* UxpHost.renderFile((file) => fs.writeFile(file.nativePath, image)).pipe(hosted({ temporary }));
            assert.deepStrictEqual(rendered, { image: new Uint8Array(image), width: 5, height: 3 });
            assert.isEmpty(yield* fs.readDirectory(temporary));
        }),
    );

    suite.effect(
        'deletes a temporary render when the caller fails to write it',
        Effect.fnUntraced(function* () {
            const [fs, temporary] = yield* Effect.all([FileSystem.FileSystem, temporaryFolder({})]);
            assert.strictEqual(yield* Effect.flip(UxpHost.renderFile(() => Effect.fail('cancelled')).pipe(hosted({ temporary }))), 'cancelled');
            assert.isEmpty(yield* fs.readDirectory(temporary));
        }),
    );
});

it.each([
    { stated: 'file:///Applications/Example.app/Contents/MacOS/Example', expected: 'file:///Applications/Example.app/' },
    { stated: new URL('file:///opt/Adobe/Photoshop'), expected: 'file:///opt/Adobe/Photoshop/' },
])('normalizes an application entry URL $stated to its bundle root', ({ stated, expected }) => {
    assert.strictEqual(Schema.decodeSync(UxpHost.Application)({ isEntry: true, url: stated }).url.href, expected);
});
