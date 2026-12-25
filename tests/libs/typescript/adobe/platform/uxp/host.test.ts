import { lstatSync, readFileSync, writeFileSync } from 'node:fs';
import { rm } from 'node:fs/promises';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { ObjectModelError } from '@rasm/object-model/errors';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { fakeHostObject } from '@rasm/testing-adobe/fake-host-object';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { UxpHost } from '@rasm/uxp/host';
import type { File } from 'adobe:uxp';
import { Effect, FileSystem, Path, Schema } from 'effect';
import sharp from 'sharp';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const hosted = ({ temporary, stat }: { readonly temporary?: string; readonly stat?: UxpHost['Service']['fs']['lstatSync'] } = {}) =>
    Effect.provideService(
        UxpHost,
        UxpHost.of({
            fs: fakeHostObject<UxpHost['Service']['fs']>({ lstatSync: stat ?? lstatSync, readFileSync }),
            uxp: fakeHostObject<UxpHost['Service']['uxp']>({
                host: fakeHostObject<UxpHost['Service']['uxp']['host'] & { readonly applicationPath: string }>({ applicationPath: '/Applications/Adobe Photoshop 2026/Adobe Photoshop.app' }),
                ...(temporary !== undefined && {
                    storage: fakeHostObject<UxpHost['Service']['uxp']['storage']>({
                        localFileSystem: fakeHostObject<UxpHost['Service']['uxp']['storage']['localFileSystem']>({
                            getTemporaryFolder: () =>
                                Promise.resolve(
                                    fakeHostObject<Awaited<ReturnType<UxpHost['Service']['uxp']['storage']['localFileSystem']['getTemporaryFolder']>>>({
                                        nativePath: temporary,
                                        createFile: (name: string) => {
                                            const nativePath = `${temporary}/${name}`;
                                            writeFileSync(nativePath, new Uint8Array());
                                            return Promise.resolve(fakeHostObject<File>({ nativePath, delete: () => rm(nativePath).then(() => 0) }));
                                        },
                                    }),
                                ),
                        }),
                    }),
                }),
            }),
        }),
    );

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('UxpHost', (suite) => {
    suite.effect(
        'decodes the host module require resolves by name through the given schema, and refuses a name it resolves none for',
        Effect.fnUntraced(function* () {
            vi.stubGlobal('require', fakeRequire({ indesign: { app: { version: '21.2' } } }));
            const [loaded, refused] = yield* Effect.all([UxpHost.require('indesign', Schema.Struct({ app: Schema.Struct({ version: Schema.String }) })), Effect.flip(UxpHost.require('photoshop', Schema.String))]);
            assert.instanceOf(refused, ObjectModelError);
            assert.deepStrictEqual([loaded, refused.reason], [{ app: { version: '21.2' } }, { _tag: 'Refused' }]);
        }),
    );

    suite.effect(
        'expresses the host application path as an escaped directory file URL',
        Effect.fnUntraced(function* () {
            const application = yield* UxpHost.application.pipe(hosted());
            assert.strictEqual(application.href, 'file:///Applications/Adobe%20Photoshop%202026/Adobe%20Photoshop.app/');
        }),
    );

    suite.effect.each([
        { stat: 'answers a present path', provide: hosted(), found: true },
        { stat: 'answers the UXP missing-file code -2', provide: hosted({ stat: vi.fn<() => never>().mockThrow(-2) }), found: false },
    ])(
        'reads a path as existing $found when its stat $stat',
        Effect.fnUntraced(function* ({ provide, found }) {
            const path = yield* Path.Path;
            const root = yield* temporaryFolder({ present: '' });
            assert.strictEqual(yield* UxpHost.exists(path.join(root, 'present')).pipe(provide), found);
        }),
    );

    suite.effect(
        'keeps a stat failure other than a missing file as a refusal carrying its cause',
        Effect.fnUntraced(function* () {
            const denied = new Error('permission denied');
            const failure = yield* Effect.flip(UxpHost.exists('/Applications').pipe(hosted({ stat: vi.fn<() => never>().mockThrow(denied) })));
            assert.deepStrictEqual([failure.reason, failure.cause], [{ _tag: 'Refused' }, denied]);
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
