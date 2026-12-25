import { assert, it } from '@effect/vitest';
import { ContentSecurityPolicy } from '@rasm/http/policy/content-security';
import { Result, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it('merge unions sources and lets none on either side give way to the override', () => {
    const merged = ContentSecurityPolicy.merge({ 'default-src': ["'none'"], 'script-src': ["'self'", 'https://assets.example'], 'object-src': ["'self'"], sandbox: true }, { 'default-src': ["'self'"], 'script-src': ["'self'", 'https://cdn.example'], 'object-src': ["'none'"], 'upgrade-insecure-requests': true });
    assert.deepStrictEqual(merged, { 'default-src': ["'self'"], 'script-src': ["'self'", 'https://assets.example', 'https://cdn.example'], 'object-src': [], sandbox: true, 'upgrade-insecure-requests': true });
});

it.each<{ readonly policy: ContentSecurityPolicy; readonly formatted: string }>([
    { policy: { 'script-src': ["'self'"], 'script-src-elem': ['https://cdn.example'], 'style-src': ["'self'"] }, formatted: "script-src 'self' 'nonce-c2NyaXB0'; script-src-elem https://cdn.example 'nonce-c2NyaXB0'; style-src 'self'; style-src-elem 'self' 'nonce-c3R5bGU='" },
    { policy: { 'script-src-elem': ["'self'"] }, formatted: "script-src-elem 'self' 'nonce-c2NyaXB0'; style-src-elem 'nonce-c3R5bGU='" },
    { policy: { 'default-src': ['https:'], sandbox: [], 'require-trusted-types-for': [] }, formatted: "default-src https:; sandbox; script-src https: 'nonce-c2NyaXB0'; style-src-elem https: 'nonce-c3R5bGU='" },
])('format grants a nonce to each script directive a policy states and to its style elements, as in $formatted', ({ policy, formatted }) => {
    assert.strictEqual(ContentSecurityPolicy.format(policy, { script: ContentSecurityPolicy.Nonce.make('c2NyaXB0'), style: ContentSecurityPolicy.Nonce.make('c3R5bGU=') }), formatted);
});

it.each<{ readonly policy: ContentSecurityPolicy; readonly formatted: string }>([
    { policy: { 'img-src': ["'NONE'"], 'font-src': ["'none'", "'self'"] }, formatted: "img-src 'none'; font-src 'self'" },
    { policy: { 'img-src': ['data:', 'data:'], sandbox: false, 'upgrade-insecure-requests': false }, formatted: 'img-src data:' },
    { policy: { 'trusted-types': [], 'require-trusted-types-for': ["'script'"], sandbox: true }, formatted: "trusted-types 'none'; require-trusted-types-for 'script'; sandbox" },
])('format states none alone or not at all, each source once and no directive turned off, as in $formatted', ({ policy, formatted }) => {
    assert.strictEqual(ContentSecurityPolicy.format(policy), formatted);
});

it.each([{ 'script-src': ["'self'; script-src-elem *"] }, { 'script-src': ["'self',script-src *"] }, { 'script-src': ["'self' *"] }, { 'script-src': ["'self'\r\nset-cookie: a=b"] }, { 'script-src': [''] }, { sandbox: ['allow-scripts; script-src *'] }, { 'report-to': 'default; script-src *' }])(
    'refuses %o, whose text would add a source, a directive or a header',
    (policy) => {
        assert.isTrue(Result.isFailure(Schema.decodeResult(ContentSecurityPolicy)(policy)));
    },
);

it.each(["abc'; script-src *", 'abc def', '', '===', 'abc==='])('refuses nonce %j', (nonce) => {
    assert.isTrue(Result.isFailure(Schema.decodeResult(ContentSecurityPolicy.Nonce)(nonce)));
});
