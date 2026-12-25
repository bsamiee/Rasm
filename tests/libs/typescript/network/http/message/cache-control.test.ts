import { assert, it } from '@effect/vitest';
import { assertNone } from '@effect/vitest/utils';
import { CacheControl } from '@rasm/http/message/cache-control';
import { Array, Duration, Result, Schema, SchemaIssue } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();

// --- [TESTS] ---------------------------------------------------------------------------

it.each<{ readonly header: string; readonly directives: ConstructorParameters<typeof CacheControl>[0] }>([
    { header: 'PUBLIC, Max-Age=3600, stale-while-revalidate=30, immutable, no-cache="Set-Cookie, authorization"', directives: { public: true, 'max-age': Duration.seconds(3600), 'stale-while-revalidate': Duration.seconds(30), immutable: true, 'no-cache': ['set-cookie', 'authorization'] } },
    { header: 'max-age="60", s-maxage=0', directives: { 'max-age': Duration.seconds(60), 's-maxage': Duration.zero } },
    { header: 'private, community="UCI"', directives: { private: true } },
    { header: 'max-stale, min-fresh=30, only-if-cached', directives: { 'max-stale': true, 'min-fresh': Duration.seconds(30), 'only-if-cached': true } },
    { header: 'max-stale=600', directives: { 'max-stale': Duration.minutes(10) } },
])('decodes $header', ({ header, directives }) => {
    assert.deepStrictEqual(Schema.decodeSync(CacheControl.FromString)(header), CacheControl.make(directives));
});

it.each<{ readonly directives: ConstructorParameters<typeof CacheControl>[0]; readonly header: string }>([
    { directives: { 'max-age': Duration.zero, 'stale-if-error': Duration.millis(90_999) }, header: 'max-age=0, stale-if-error=90' },
    { directives: { private: true, 'no-cache': ['etag', 'content-type'] }, header: 'private, no-cache="etag, content-type"' },
])('states $header', ({ directives, header }) => {
    assert.strictEqual(CacheControl.make(directives).header, header);
});

it.each([{ 'max-age': Duration.infinity }, { 'min-fresh': Duration.seconds(-1) }, { private: ['set cookie'] }] as const)('refuses %o, which no header can state', (directives) => {
    assertNone(CacheControl.makeOption(directives));
});

it.each([
    { header: 'max-age=60', shared: true },
    { header: 'private="set-cookie"', shared: true },
    { header: 'private', shared: false },
    { header: 'no-store', shared: false },
])('isShared is $shared for $header', ({ header, shared }) => {
    assert.strictEqual(Schema.decodeSync(CacheControl.FromString)(header).isShared, shared);
});

it.each([
    { header: 'max-age=-1', broken: ['max-age'] },
    { header: 'public, s-maxage=1.5', broken: ['s-maxage'] },
    { header: 'max-age="soon", stale-if-error', broken: ['max-age', 'stale-if-error'] },
    { header: 'no-store=1', broken: ['no-store'] },
    { header: 'private="set cookie"', broken: ['private'] },
    { header: '=60', broken: [] },
])('refuses $header for its directives $broken', ({ header, broken }) => {
    const { issue } = Schema.decodeResult(CacheControl.FromString)(header, { errors: 'all' }).pipe(Result.flip, Result.getOrThrow);
    assert.deepStrictEqual(Array.dedupe(formatIssue(issue).issues.flatMap(({ path = [] }) => path.slice(0, 1))), broken);
});
