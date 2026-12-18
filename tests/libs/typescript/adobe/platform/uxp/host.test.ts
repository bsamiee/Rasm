import { assert, it } from '@effect/vitest';
import { Containment } from '@rasm/object-model/containment';
import { ObjectModelError } from '@rasm/object-model/errors';
import { hostRequire } from '@rasm/testing/adobe/host-require';
import { UxpHost } from '@rasm/uxp/host';
import fs from 'adobe:fs';
import uxp from 'adobe:uxp';
import { Effect, Layer, Option, Path, Schema, Stream } from 'effect';
import sharp from 'sharp';
import { vi } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const native = vi.hoisted(() => ({
    applicationPath: '/Applications/Adobe Photoshop 2026/Adobe Photoshop.app',
    stat: vi.fn<(path: string) => unknown>(),
    read: vi.fn<(path: string) => Uint8Array>(),
    create: vi.fn<(name: string, options: { readonly overwrite: boolean }) => Promise<{ readonly nativePath: string; readonly delete: () => Promise<void> }>>(),
}));

// --- [OPERATIONS] ----------------------------------------------------------------------

const hostLayer = Layer.merge(Layer.succeed(UxpHost, { fs, uxp }), Path.layer);
const stat = (configure: (mock: typeof native.stat) => void) =>
    Effect.acquireRelease(
        Effect.sync(() => configure(native.stat)),
        () =>
            Effect.sync(() => {
                native.stat.mockReset();
            }),
    );
const renderStorage = () =>
    Effect.acquireRelease(
        Effect.sync(() => {
            const files = new Map<string, Uint8Array>();
            native.create.mockImplementation((name, options) => {
                assert.isTrue(options.overwrite);
                const nativePath = `/fixture/temp/${name}`;
                files.set(nativePath, new Uint8Array());
                return Promise.resolve({
                    nativePath,
                    delete: () => {
                        files.delete(nativePath);
                        return Promise.resolve();
                    },
                });
            });
            native.read.mockImplementation((path) => {
                const stored = files.get(path);
                assert.isDefined(stored);
                return stored;
            });
            native.stat.mockImplementation((path) => {
                assert.isTrue(files.has(path));
                return {};
            });
            return files;
        }),
        () =>
            Effect.sync(() => {
                native.stat.mockReset();
                native.read.mockReset();
                native.create.mockReset();
            }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

vi.mock<unknown>(import('adobe:uxp'), () => ({ default: { host: { applicationPath: native.applicationPath }, storage: { localFileSystem: { getTemporaryFolder: () => Promise.resolve({ nativePath: '/fixture/temp', createFile: native.create }) } } } }));
vi.mock<unknown>(import('adobe:fs'), () => ({ default: { lstatSync: native.stat, readFileSync: (path: string) => native.read(path) } }));

it.effect('names the body line an error was built on when the body read its stack before throwing', () =>
    Effect.gen(function* () {
        const failed = yield* Effect.flip(UxpHost.execute(new Containment({}, {}), "(function body() {\n    const first = 1;\n    const error = new Error('early ' + first);\n    void error.stack;\n    throw error;\n})"));
        assert.instanceOf(failed, ObjectModelError);
        assert.deepStrictEqual([failed.reason, failed.subject], [{ _tag: 'Thrown', line: Option.some(3) }, 'early 1']);
    }),
);

it.effect(
    'decodes the host module require resolves by name through the given schema, and refuses a name it resolves none for',
    Effect.fnUntraced(function* () {
        vi.stubGlobal('require', hostRequire({ indesign: { app: { version: '21.2' } } }));
        const [loaded, refused] = yield* Effect.all([UxpHost.require('indesign', Schema.Struct({ app: Schema.Struct({ version: Schema.String }) })), Effect.flip(UxpHost.require('photoshop', Schema.String))]);
        assert.instanceOf(refused, ObjectModelError);
        assert.deepStrictEqual([loaded, refused.reason, refused.subject], [{ app: { version: '21.2' } }, { _tag: 'Refused' }, "require('photoshop')"]);
    }),
);

it.effect('streams the arguments of each host listener call and removes the listener it added once the stream ends', () =>
    Effect.gen(function* () {
        const added = new Set<(...args: readonly [number, string]) => void>();
        const heard = yield* UxpHost.listen<readonly [number, string]>('suite updates', {
            add: (listener) => {
                added.add(listener);
                listener(3, 'three');
                listener(5, 'five');
            },
            remove: (listener) => added.delete(listener),
        }).pipe(Stream.take(2), Stream.runCollect);
        assert.deepStrictEqual(
            [heard, added.size],
            [
                [
                    [3, 'three'],
                    [5, 'five'],
                ],
                0,
            ],
        );
    }),
);

it.each([
    { stated: 'file:///Applications/Example.app/Contents/MacOS/Example', expected: 'file:///Applications/Example.app/' },
    { stated: new URL('file:///opt/Adobe/Photoshop'), expected: 'file:///opt/Adobe/Photoshop/' },
])('normalizes an application entry URL $stated to its bundle root', ({ stated, expected }) => {
    const entry = Schema.decodeSync(UxpHost.Application)({ isEntry: true, url: stated });
    assert.strictEqual(entry.url.href, expected);
});

it.effect(
    'expresses the host application path as an escaped directory file URL',
    Effect.fnUntraced(function* () {
        const application = yield* UxpHost.application.pipe(Effect.provide(hostLayer));
        assert.strictEqual(application.href, 'file:///Applications/Adobe%20Photoshop%202026/Adobe%20Photoshop.app/');
    }),
);

it.effect(
    'answers the UXP missing-file error code -2 as an absent path',
    Effect.fnUntraced(function* () {
        yield* stat((mock) => {
            mock.mockThrow(-2);
        });
        assert.isFalse(yield* UxpHost.exists(native.applicationPath).pipe(Effect.provide(hostLayer)));
    }),
);

it.effect(
    'a non-missing stat failure remains a refused operation',
    Effect.fnUntraced(function* () {
        const denied = new Error('permission denied');
        yield* stat((mock) => {
            mock.mockThrow(denied);
        });
        const failure = yield* Effect.flip(UxpHost.exists(native.applicationPath).pipe(Effect.provide(hostLayer)));
        assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Refused' }, `stat of ${native.applicationPath}`]);
        assert.strictEqual(failure.cause, denied);
    }),
);

it.effect(
    'rejects evaluated code that is not a callable script and restores the stack hook',
    Effect.fnUntraced(function* () {
        const original: unknown = Reflect.get(Error, 'prepareStackTrace');
        const invalid = yield* Effect.flip(UxpHost.evaluate({}, '42').pipe(Effect.scoped));
        assert.deepStrictEqual([invalid.reason, invalid.subject, Reflect.get(Error, 'prepareStackTrace')], [{ _tag: 'Invalid' }, 'code evaluates to number, not a body function', original]);
    }),
);

it.effect(
    'runs an async body under the step wrapper, resolves object specifiers, and encodes undefined fields and non-finite numbers',
    Effect.fnUntraced(function* () {
        const root = { document: { title: 'Plan' } };
        const result = yield* UxpHost.execute(new Containment(root, {}), "(async function () { return { title: resolve('/document').title, pages: [undefined, Infinity], missing: undefined }; })", (run) => UxpHost.preserve(root.document, { title: 'During' }).pipe(Effect.andThen(run), Effect.scoped));
        assert.deepStrictEqual(result, Option.some({ title: 'During', pages: [null, null] }));
        assert.strictEqual(root.document.title, 'Plan');
    }),
);

it.effect(
    'encodes an object resolved from containment as a portable reference',
    Effect.fnUntraced(function* () {
        const root = { document: { typename: 'Document', name: 'Plan' } };
        const containment = new Containment(root, { document: Containment.kind({ property: (owner: typeof root) => owner.document }) });
        const result = yield* UxpHost.execute(containment, "(function () { return resolve('/document'); })");
        assert.deepStrictEqual(result, Option.some({ type: 'Document', specifier: '/document', name: 'Plan', valid: true }));
    }),
);

it.effect(
    'refuses a circular script result at its encoding boundary',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(UxpHost.execute(new Containment({}, {}), '(function () { const self = {}; self.link = self; return self; })'));
        assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Refused' }, 'result']);
        assert.instanceOf(failure.cause, TypeError);
    }),
);

it.effect(
    'reports the source line when an asynchronous script rejects',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(UxpHost.execute(new Containment({}, {}), "(async function body() {\n await Promise.resolve();\n throw new Error('late');\n})"));
        assert.deepStrictEqual([failure.reason, failure.subject], [{ _tag: 'Thrown', line: Option.some(3) }, 'late']);
    }),
);

it.effect(
    'encodes a return of undefined as an absent result, not null',
    Effect.fnUntraced(function* () {
        const result = yield* UxpHost.execute(new Containment({}, {}), '(function () {})');
        assert.deepStrictEqual(result, Option.none());
    }),
);

it.effect(
    'restores replaced preferences at scope exit after a body fails',
    Effect.fnUntraced(function* () {
        const prefs = { level: 'interactive', visible: true };
        const failed = yield* Effect.flip(UxpHost.preserve(prefs, { level: 'silent' }).pipe(Effect.andThen(Effect.sync(() => assert.deepStrictEqual(prefs, { level: 'silent', visible: true }))), Effect.andThen(Effect.fail('cancelled')), Effect.scoped));
        assert.strictEqual(failed, 'cancelled');
        assert.deepStrictEqual(prefs, { level: 'interactive', visible: true });
    }),
);

it.effect(
    'rolls back preferences changed before a later setter refuses the replacement',
    Effect.fnUntraced(function* () {
        const prefs = {
            level: 'interactive',
            get visible() {
                return true;
            },
            set visible(next: boolean) {
                Option.liftPredicate(next, Boolean).pipe(Option.getOrThrowWith(() => new Error('locked')));
            },
        };
        const failed = yield* Effect.flip(UxpHost.preserve(prefs, { level: 'silent', visible: false }).pipe(Effect.scoped));
        assert.deepStrictEqual([failed.reason, failed.subject], [{ _tag: 'Refused' }, 'properties level, visible']);
        assert.strictEqual(prefs.level, 'interactive');
    }),
);

it.live(
    'returns the bytes and dimensions of a written render, deleting the temporary file',
    Effect.fnUntraced(function* () {
        const files = yield* renderStorage();
        const image = yield* Effect.promise(() =>
            sharp({ create: { width: 5, height: 3, channels: 4, background: { r: 34, g: 56, b: 78, alpha: 1 } } })
                .png()
                .toBuffer(),
        );
        const rendered = yield* UxpHost.renderFile((file) =>
            Effect.sync(() => {
                assert.match(file.nativePath, /^\/fixture\/temp\/render-.+\.png$/v);
                files.set(file.nativePath, image);
            }),
        ).pipe(Effect.provide(hostLayer));
        assert.deepStrictEqual(rendered, { image: new Uint8Array(image), width: 5, height: 3 });
        assert.strictEqual(files.size, 0);
    }),
);

it.effect(
    'deletes a temporary render even when the caller cannot write it',
    Effect.fnUntraced(function* () {
        const files = yield* renderStorage();
        const failure = yield* Effect.flip(
            UxpHost.renderFile((file) => {
                assert.isTrue(files.has(file.nativePath));
                return Effect.fail('cancelled');
            }).pipe(Effect.provide(hostLayer)),
        );
        assert.strictEqual(failure, 'cancelled');
        assert.strictEqual(files.size, 0);
    }),
);
