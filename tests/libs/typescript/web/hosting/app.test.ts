import { assert, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { App } from '@rasm/web-hosting/app';
import { HostingError } from '@rasm/web-hosting/errors';
import { Cron, Result } from 'effect';
import { vi } from 'vitest';

// --- [TESTS] ---------------------------------------------------------------------------

it('derives resource names for both environments at the preview length limit', () => {
    const name = 'a'.repeat(47);
    const app = App.make({ name, env: { DATA_DB: App.Binding.Sqlite() } });
    assert.strictEqual(app.resourceName('production', 'DATA_DB'), `${name}-data-db`);
    assert.strictEqual(app.resourceName('preview', 'DATA_DB'), `${name}-data-db-preview`);
    assert.strictEqual(app.resourceName('preview', 'DATA_DB').length, 63);
});

it.each([
    { expression: '0 3 * * 1', next: '2026-12-28T03:00:00.000Z', trigger: '0 3 * * 2' },
    { expression: '0 17 * * sun', next: '2026-12-27T17:00:00.000Z', trigger: '0 17 * * 1' },
    { expression: '10 7 * * mon-fri', next: '2026-12-28T07:10:00.000Z', trigger: '10 7 * * 2,3,4,5,6' },
    { expression: '0 3 * * 7', next: '2026-12-27T03:00:00.000Z', trigger: '0 3 * * 1' },
    { expression: '30 4 1 * *', next: '2027-01-01T04:30:00.000Z', trigger: '30 4 1 * *' },
    { expression: '* * * * *', next: '2026-12-25T12:01:00.000Z', trigger: '* * * * *' },
])('fires $expression at $next in any zone, and under $trigger where Cloudflare counts weekdays from Sunday as 1', ({ expression, next, trigger }) => {
    vi.stubEnv('TZ', 'America/New_York');
    const { schedules, cronTriggers } = App.make({ name: 'drawing', schedules: { archive: expression } });
    assert.deepStrictEqual({ next: Cron.next(schedules.archive, '2026-12-25T12:00:00.000Z').toISOString(), cronTriggers }, { next, cronTriggers: { [trigger]: ['archive'] } });
});

it.each([
    { name: 'a'.repeat(56), env: {}, subject: 'name' },
    { name: 'a'.repeat(48), env: { DATA_DB: App.Binding.Sqlite() }, subject: 'env.DATA_DB' },
    { name: 'drawing-', env: {}, subject: 'name' },
    { name: 'drawing', env: { APP_ENVIRONMENT: App.Binding.Text({ value: 'preview' }) }, subject: 'env.APP_ENVIRONMENT' },
    { name: 'drawing', env: { APP_ASSETS_BINDING: App.Binding.Text({ value: 'assets' }) }, subject: 'env.APP_ASSETS_BINDING' },
    { name: 'drawing', env: { DATA__DB: App.Binding.Sqlite() }, subject: 'env.DATA__DB' },
    { name: 'drawing', domains: ['https://drawing.example'], subject: 'domains.https://drawing.example' },
    { name: 'drawing', schedules: { archive: '0 25 * * *' }, subject: 'schedules.archive' },
])('rejects invalid declaration $subject for $name', ({ name, env = {}, domains = [], schedules = {}, subject }) => {
    const failure = Result.try(() => App.make({ name, env, domains, schedules })).pipe(Result.flip, Result.getOrThrow);
    assertInstanceOf(failure, HostingError);
    assert.deepStrictEqual({ reason: failure.reason._tag, subject: failure.subject }, { reason: 'Invalid', subject });
});
