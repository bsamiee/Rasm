import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { Color } from '@rasm/color/color';
import { AdaptiveColor } from '@rasm/color/theme/adaptive';
import { siteIcons } from '@rasm/web-hosting/vite/site-icons.node';
import { Effect, FileSystem, Layer, Path, Record, Schedule } from 'effect';
import { FetchHttpClient, HttpClient } from 'effect/http';
import { createServer } from 'vite';

// --- [FIXTURES] ------------------------------------------------------------------------

const drawingOf = (size: number, height: number) => `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${size} ${size}" fill="currentColor"><rect width="${size}" height="${height}"/></svg>`;

const serve = (root: string) =>
    Effect.acquireRelease(
        Effect.promise(async () => {
            const server = await createServer({ configFile: false, root, logLevel: 'silent', server: { host: '127.0.0.1', port: 0 }, plugins: [siteIcons({ fill: AdaptiveColor.of(Color.black, Color.white), background: AdaptiveColor.of(Color.white), icon: 'mark.svg' })] });
            return server.listen();
        }),
        (server) => Effect.promise(() => server.close()),
    );

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Layer.merge(layer, FetchHttpClient.layer), { excludeTestServices: true })('siteIcons', (suite) => {
    suite.effect(
        'serves the icon from a drawing of a closer size as soon as one joins it',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const root = yield* Effect.flatMap(fs.makeTempDirectoryScoped(), (folder) => fs.realPath(folder));
            yield* fs.writeFileString(path.join(root, 'mark.svg'), drawingOf(32, 32));
            const { resolvedUrls, watcher } = yield* serve(root);
            const favicon = HttpClient.get(new URL('favicon.ico', resolvedUrls?.local[0])).pipe(
                Effect.flatMap(({ arrayBuffer }) => arrayBuffer),
                Effect.map((body) => new Uint8Array(body).toHex()),
            );
            const awaited = Schedule.spaced('20 millis');
            yield* Effect.repeat(
                Effect.sync(() => watcher.getWatched()),
                { until: (folders) => Record.values(folders).flat().includes('mark.svg'), schedule: awaited },
            );
            const before = yield* favicon;
            yield* fs.writeFileString(path.join(root, 'mark-24.svg'), drawingOf(24, 12));
            const after = yield* favicon.pipe(Effect.repeat({ until: (served) => served !== before, schedule: awaited }), Effect.timeout('10 seconds'));
            assert.notStrictEqual(after, before);
        }),
    );
});
