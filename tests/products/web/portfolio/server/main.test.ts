import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layerNodeHttp } from '@effect/platform-node/NodeHttpClient';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { startApp } from '@rasm/testing/web/start-app';
import { startWorker } from '@rasm/testing/web/start-worker';
import { validateHtml } from '@rasm/testing/web/validate-html';
import { App } from '@rasm/web-hosting/app';
import { Identity } from '@rasm/web-hosting/auth/identity';
import { Effect, FileSystem, Layer, Record, Struct } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const hosts = {
    Node: (state: string, identity: Readonly<Record<string, string>>) =>
        startApp({
            entry: join(import.meta.dirname, '../../../../../.artifacts/vite/@rasm/portfolio/node/index.js'),
            env: { LOG_LEVEL: 'warning', DB: join(state, 'portfolio.sqlite'), BUCKET: 'portfolio', AWS_ENDPOINT_URL_S3: 'https://storage.example', AWS_REGION: 'auto', AWS_ACCESS_KEY_ID: 'portfolio', AWS_SECRET_ACCESS_KEY: 'portfolio', ...identity },
        }),
    workerd: (state: string, identity: Readonly<Record<string, string>>) => startWorker({ root: dirname(fileURLToPath(import.meta.resolve('@rasm/portfolio/package.json'))), state, env: { LOG_LEVEL: 'warning', ...identity } }),
};

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Layer.merge(layerNodeHttp, layer), { excludeTestServices: true, timeout: '1 minute' })('built server', (methods) => {
    methods.effect.each(['Node', 'workerd'] as const)(
        'answers its probes, its page, the script that page names and an address it does not have on %s',
        Effect.fnUntraced(function* (host) {
            const [state, identity] = yield* Effect.all([FileSystem.FileSystem.use((files) => files.makeTempDirectoryScoped()), Identity.encodeEnv({ _tag: 'ForwardAuth', id: 'x-forwarded-user', email: 'x-forwarded-email', logout: '/' })]);
            const { client } = yield* hosts[host](state, identity);
            assert.deepStrictEqual(yield* Effect.forEach(Record.values(App.probes), (path) => Effect.map(client.get(path), Struct.get('status'))), [204, 204]);
            const page = yield* client.get('/');
            const html = yield* page.text;
            const nonce = /'nonce-(?<nonce>[^']+)'/v.exec(page.headers['content-security-policy'] ?? '')?.groups?.['nonce'];
            const inline = html
                .matchAll(/<script(?<attributes>[^>]*)>/gv)
                .flatMap(({ groups: { attributes = '' } = {} }) => (attributes.includes(' src=') ? [] : [{ type: /type="(?<type>[^"]+)"/v.exec(attributes)?.groups?.['type'], allowed: attributes.includes(` nonce="${nonce}"`) }]))
                .toArray();
            assert.deepStrictEqual({ status: page.status, inline }, { status: 200, inline: ['importmap', 'application/json'].map((type) => ({ type, allowed: true })) }, html);
            yield* validateHtml(html);
            const script = yield* Effect.fromNullishOr(/<script [^>]*src="(?<src>[^"]+)"/v.exec(html)?.groups?.['src']).pipe(Effect.flatMap((src) => client.get(src)));
            assert.strictEqual(script.status, 200);
            const unknown = yield* client.get('/works/harbour');
            const missing = yield* unknown.text;
            assert.deepStrictEqual({ status: unknown.status, title: /<title[^>]*>(?<title>[^<]*)/v.exec(missing)?.groups?.['title'] }, { status: 404, title: 'Page not found · Portfolio' });
            yield* validateHtml(missing);
        }),
    );
});
