import { assert, it } from '@effect/vitest';
import { CacheControl } from '@rasm/http/message/cache-control';
import { Duration, Result, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.each<{ readonly header: string; readonly directives: CacheControl }>([
    { header: 'PUBLIC, Max-Age=3600, stale-while-revalidate=30, immutable, no-cache="Set-Cookie, authorization"', directives: { public: true, 'max-age': Duration.seconds(3600), 'stale-while-revalidate': Duration.seconds(30), immutable: true, 'no-cache': ['set-cookie', 'authorization'] } },
    { header: 'max-age="60", s-maxage=0', directives: { 'max-age': Duration.seconds(60), 's-maxage': Duration.zero } },
    { header: 'private, community="UCI"', directives: { private: true } },
])('decodes $header', ({ header, directives }) => {
    assert.deepStrictEqual(Schema.decodeSync(CacheControl)(header), directives);
});

it.each<{ readonly directives: CacheControl; readonly header: string }>([
    { directives: { 'max-age': Duration.zero, 'stale-if-error': Duration.millis(90_999) }, header: 'max-age=0, stale-if-error=90' },
    { directives: { private: true, 'no-cache': ['etag', 'content-type'] }, header: 'private, no-cache="etag, content-type"' },
])('encodes $header', ({ directives, header }) => {
    assert.strictEqual(Schema.encodeSync(CacheControl)(directives), header);
});

it.each([
    { header: 'max-age=60', shared: true },
    { header: 'private="set-cookie"', shared: true },
    { header: 'private', shared: false },
    { header: 'no-store', shared: false },
])('isShared is $shared for $header', ({ header, shared }) => {
    assert.strictEqual(CacheControl.isShared(Schema.decodeSync(CacheControl)(header)), shared);
});

it.each(['max-age=-1', 'max-age=1.5', 'max-age="soon"', 'max-age', '=60'])('refuses %s', (header) => {
    assert.isTrue(Result.isFailure(Schema.decodeResult(CacheControl)(header)));
});
