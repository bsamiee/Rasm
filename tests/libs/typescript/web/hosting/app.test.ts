import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { App } from '@rasm/web-hosting/app';
import { HostingError } from '@rasm/web-hosting/errors';
import { Result } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('derives resource names for both environments at the preview length limit', () => {
    const name = 'a'.repeat(47);
    const app = App.make({ name, env: { DATA_DB: App.Binding.Sqlite() } });
    assert.strictEqual(app.resourceName('production', 'DATA_DB'), `${name}-data-db`);
    assert.strictEqual(app.resourceName('preview', 'DATA_DB'), `${name}-data-db-preview`);
    assert.strictEqual(app.resourceName('preview', 'DATA_DB').length, 63);
});

it.each([
    { name: 'a'.repeat(56), env: {}, subject: 'name' },
    { name: 'a'.repeat(48), env: { DATA_DB: App.Binding.Sqlite() }, subject: 'env.DATA_DB' },
    { name: 'drawing-', env: {}, subject: 'name' },
    { name: 'drawing', env: { APP_ENVIRONMENT: App.Binding.Text({ value: 'preview' }) }, subject: 'env.APP_ENVIRONMENT' },
    { name: 'drawing', env: { APP_ASSETS_BINDING: App.Binding.Text({ value: 'assets' }) }, subject: 'env.APP_ASSETS_BINDING' },
    { name: 'drawing', env: { DATA__DB: App.Binding.Sqlite() }, subject: 'env.DATA__DB' },
])('rejects invalid declaration $subject for $name', ({ name, env, subject }) => {
    const failure = Result.try(() => App.make({ name, env })).pipe(Result.flip, Result.getOrThrow);
    assertInstanceOf(failure, HostingError);
    assert.deepStrictEqual({ reason: failure.reason._tag, subject: failure.subject }, { reason: 'Invalid', subject });
});
