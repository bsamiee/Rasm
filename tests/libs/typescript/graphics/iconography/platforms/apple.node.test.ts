import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { IconComposer } from '@rasm/iconography/platforms/apple';
import { AppleIcons } from '@rasm/iconography/platforms/apple.node';
import { Effect, FileSystem, Path, Record } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('AppleIcons', (suite) => {
    suite.effect(
        'writes the bundle to every document path and clears what an earlier one left',
        Effect.fnUntraced(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const iconsDir = yield* fs.makeTempDirectoryScoped();
            const documents = ['App.icon', 'Helper.icon'].map((name) => path.join(iconsDir, 'products', name));
            const assetsDir = path.join(iconsDir, 'products', 'App.icon', 'Assets');
            yield* fs.writeFileString(path.join(iconsDir, 'mark-24.svg'), '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><rect x="4" y="4" width="16" height="16"/></svg>');
            yield* fs.makeDirectory(assetsDir, { recursive: true });
            yield* fs.writeFileString(path.join(assetsDir, 'stale.svg'), '');

            yield* AppleIcons.write({ iconsDir, stem: 'mark', documents, extent: 512, stroke: 0.08 });

            const bundles = yield* Effect.forEach(documents, (document) => Effect.all({ 'icon.json': fs.readFile(path.join(document, 'icon.json')), 'Assets/mark.svg': fs.readFile(path.join(document, 'Assets', 'mark.svg')) }).pipe(Effect.flatMap(IconComposer.decode)));
            assert.deepStrictEqual(
                bundles.map(({ assets }) => Record.keys(assets)),
                documents.map(() => ['mark.svg']),
            );
            assert.deepStrictEqual(
                yield* Effect.forEach(documents, (document) => fs.readDirectory(path.join(document, 'Assets'))),
                documents.map(() => ['mark.svg']),
            );
        }),
    );
});
