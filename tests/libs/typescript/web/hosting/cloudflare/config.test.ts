import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { CacheControl } from '@rasm/http/message/cache-control';
import { App } from '@rasm/web-hosting/app';
import { cloudflareConfig } from '@rasm/web-hosting/cloudflare/config.node';
import { HostingError } from '@rasm/web-hosting/errors';
import { Duration, Result } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { date: '2026-08-03', flags: [], expected: ['enable_request_signal', 'nodejs_als'] },
    { date: '2026-08-04', flags: [], expected: ['enable_request_signal'] },
    { date: '2026-11-16', flags: ['nodejs_compat'], expected: ['nodejs_compat', 'enable_request_signal'] },
    { date: '2026-11-17', flags: [], expected: [] },
    { date: '2026-08-03', flags: ['nodejs_als', 'enable_request_signal'], expected: ['nodejs_als', 'enable_request_signal'] },
    { date: '2026-08-03', flags: ['disable_request_signal'], expected: ['disable_request_signal', 'nodejs_als'] },
])('selects non-duplicated compatibility flags for $date and $flags', ({ date, flags, expected }) => {
    const app = App.make({ name: 'drawing', env: {} });
    assert.deepStrictEqual(cloudflareConfig(app, { compatibilityDate: date, compatibilityFlags: flags }).worker.compatibilityFlags, expected);
});

it('declares application and static asset bindings when static assets are configured', () => {
    const app = App.make({ name: 'drawing', env: { DRAWING_TITLE: App.Binding.Text({ value: 'Library' }), LAYOUT: App.Binding.Json({ value: { rows: 7, columns: 3 } }), DRAWINGS: App.Binding.Sqlite() } });
    const { worker } = cloudflareConfig(app, { compatibilityDate: '2026-11-17', assets: { htmlHandling: 'none' } });
    assert.strictEqual(worker.name, 'drawing');
    assert.deepInclude(worker.env, {
        DRAWING_TITLE: { type: 'text', value: 'Library' },
        LAYOUT: { type: 'json', value: { rows: 7, columns: 3 } },
        DRAWINGS: { type: 'd1', name: 'drawing-drawings' },
        ASSETS: { type: 'assets' },
        APP_ASSETS_BINDING: { type: 'text', value: 'ASSETS' },
        APP_ENVIRONMENT: { type: 'text', value: 'production' },
    });
});

it('does not advertise an asset binding when no static assets are deployed and enables shared caching for public documents', () => {
    const app = App.make({ name: 'drawing', env: {}, cache: { document: CacheControl.make({ public: true, 'max-age': Duration.seconds(19) }) } });
    const { worker } = cloudflareConfig(app, { compatibilityDate: '2026-11-17' });
    assert.deepStrictEqual(worker.env?.['APP_ASSETS_BINDING'], { type: 'json', value: null });
    assert.notProperty(worker.env, 'ASSETS');
    assert.deepStrictEqual(worker.cache, { enabled: true });
});

it.each(['DRAWINGS', 'APP_ENVIRONMENT', 'APP_ASSETS_BINDING'])('refuses a conflicting worker binding $variable', (variable) => {
    const app = App.make({ name: 'drawing', env: { DRAWINGS: App.Binding.Sqlite() } });
    const failure = Result.try(() => cloudflareConfig(app, { compatibilityDate: '2026-11-17', env: { [variable]: { type: 'text', value: 'different' } } })).pipe(Result.flip, Result.getOrThrow);
    assertInstanceOf(failure, HostingError);
    assert.deepStrictEqual({ reason: failure.reason._tag, subject: failure.subject }, { reason: 'Invalid', subject: `env.${variable}` });
});
