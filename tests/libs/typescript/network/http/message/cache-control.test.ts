import { assert, it } from '@effect/vitest';
import { assertSuccess, assertTrue } from '@effect/vitest/utils';
import { CacheControl } from '@rasm/http/message/cache-control';
import { Duration, Result, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('decodes RFC 9111 directive arguments and case-insensitive names', () => {
    const decoded = Schema.decodeSync(CacheControl)('PUBLIC, Max-Age=3600, s-maxage=60, stale-while-revalidate=30, immutable, no-cache="set-cookie, authorization"');
    assert.deepStrictEqual(decoded, { public: true, 'max-age': Duration.seconds(3600), 's-maxage': Duration.seconds(60), 'stale-while-revalidate': Duration.seconds(30), immutable: true, 'no-cache': ['set-cookie', 'authorization'] });
});

it('encodes qualified directives and delta seconds', () => {
    assert.strictEqual(Schema.encodeSync(CacheControl)(CacheControl.noStore), 'private, no-store');
    assert.strictEqual(Schema.encodeSync(CacheControl)({ 'max-age': Duration.zero, 'stale-if-error': Duration.seconds(90), 'no-cache': ['etag', 'content-type'] }), 'max-age=0, stale-if-error=90, no-cache="etag, content-type"');
    assertSuccess(Schema.decodeResult(CacheControl)('max-age=0, stale-if-error=90'), { 'max-age': Duration.zero, 'stale-if-error': Duration.seconds(90) });
});

it.each([
    { header: 'private', expected: false },
    { header: 'no-store', expected: false },
    { header: 'private="set-cookie"', expected: true },
])('cache control evaluates shared storage for $header as $expected', ({ header, expected }) => {
    assert.strictEqual(CacheControl.isShared(Schema.decodeSync(CacheControl)(header)), expected);
});

it.each(['max-age=-1', '===invalid==='])('cache control rejects malformed directive %s', (header) => {
    const decoded = Schema.decodeResult(CacheControl)(header);
    assertTrue(Result.isFailure(decoded));
    assert.strictEqual(decoded.failure._tag, 'SchemaError');
});
