import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { chromium } from '@playwright/test';
import { runProcess } from '@rasm/process/run';
import { DevTools } from '@rasm/web-extension/devtools.node';
import { Effect, FileSystem } from 'effect';
import { prepareChrome } from '#/prepare-chrome';

// --- [FIXTURES] ------------------------------------------------------------------------

const FORMS = [
    { form: 'the driver', install: (folder: string) => Effect.asVoid(DevTools.install(folder)) },
    { form: 'the command another machine runs', install: (folder: string) => Effect.asVoid(runProcess(DevTools.installCommand(folder))) },
];

const connect = (address: string) => Effect.acquireDisposable(Effect.promise(() => chromium.connectOverCDP(address)));

const listExtensions = (address: string) =>
    connect(address).pipe(
        Effect.flatMap((browser) => Effect.promise(() => browser.newBrowserCDPSession())),
        Effect.flatMap((session) => Effect.promise(() => session.send('Extensions.getExtensions'))),
        Effect.map(({ extensions }) => extensions.map(({ name, enabled, path }) => ({ name, enabled, path }))),
    );

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('DevTools', (suite) => {
    suite.effect.each(FORMS)(
        'keeps a build installed through $form across a restart of Chrome',
        Effect.fnUntraced(function* ({ install }) {
            const fs = yield* FileSystem.FileSystem;
            const start = yield* prepareChrome;
            const path = join(yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath), 'drawing tools');
            yield* fs.makeDirectory(path);
            yield* fs.writeFileString(join(path, 'manifest.json'), '{ "manifest_version": 3, "name": "Drawing tools", "version": "1.0.0" }');
            yield* start().pipe(Effect.andThen(DevTools.connect), Effect.andThen(install(path)), Effect.scoped);
            const restarted = yield* Effect.flatMap(start(), listExtensions);
            assert.deepStrictEqual(restarted, [{ name: 'Drawing tools', enabled: true, path }]);
        }, Effect.scoped),
    );

    suite.effect.each(FORMS)(
        'fails through $form with the words Chrome refuses a build with, leaving no page open',
        Effect.fnUntraced(function* ({ install }) {
            const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
            const start = yield* prepareChrome;
            const address = yield* start();
            yield* DevTools.connect;
            const refused = yield* Effect.flip(install(folder));
            assert.include(refused.message, 'Manifest file is missing or unreadable');
            const browser = yield* connect(address);
            assert.deepStrictEqual(
                browser.contexts().flatMap((context) => context.pages().map((page) => page.url())),
                ['about:blank'],
            );
        }, Effect.scoped),
    );
});
