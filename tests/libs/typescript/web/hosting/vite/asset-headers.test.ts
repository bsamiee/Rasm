import { mkdtempDisposableSync } from 'node:fs';
import { writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { assert, it } from '@effect/vitest';
import { CacheControl } from '@rasm/http/message/cache-control';
import { App } from '@rasm/web-hosting/app';
import { assetHeaders } from '@rasm/web-hosting/vite/asset-headers.node';
import { Duration } from 'effect';
import { build } from 'vite';

// --- [TESTS] ---------------------------------------------------------------------------

it('writes the static asset header manifest using the configured Vite base and asset directory', async () => {
    using folder = mkdtempDisposableSync(join(tmpdir(), 'rasm-hosting-vite-'));
    const entry = join(folder.path, 'index.html');
    await writeFile(entry, '<!doctype html><html><head><title>Drawings</title></head><body></body></html>');
    const app = App.make({ name: 'drawing', env: {}, responses: false, cache: { publicAsset: CacheControl.make({ public: true, 'max-age': Duration.seconds(19) }), hashedAsset: CacheControl.make({ public: true, 'max-age': Duration.days(1), immutable: true }) } });
    const output = await build({ configFile: false, root: folder.path, base: '/gallery/', logLevel: 'silent', plugins: [assetHeaders(app)], build: { write: false, assetsDir: 'static' } });
    assert('output' in output);
    const headers = output.output.find((file) => file.fileName === '_headers');
    assert(headers?.type === 'asset');
    assert.strictEqual(headers.source, '/gallery/*\n  Cache-Control: public, max-age=19\n/gallery/static/*\n  ! Cache-Control\n  Cache-Control: public, max-age=86400, immutable\n');
});
