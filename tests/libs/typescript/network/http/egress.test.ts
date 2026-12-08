import { assert, it } from '@effect/vitest';
import { Egress } from '@rasm/http/egress';
import { Equal, Result, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const refused = [
    'http://hooks.example.com/in',
    'https://user:pass@hooks.example.com/in',
    'https://hooks.example.com:0/in',
    'https://./',
    'https://localhost/hook',
    'https://local/',
    'https://internal/',
    'https://api.internal/hook',
    'https://127.0.0.1/hook',
    'https://10.0.0.5/hook',
    'https://169.254.169.254/latest/meta-data',
    'https://100.64.0.1/hook',
    'https://[::1]/hook',
    'https://[::ffff:127.0.0.1]/hook',
    'https://[::127.0.0.1]/hook',
    'https://[fec0::1]/hook',
    'https://[2001:db8::1]/hook',
];

// --- [OPERATIONS] ----------------------------------------------------------------------

it('refuses SSRF targets across URL syntax, private and reserved IPv4 and IPv6, CIDR inputs, allowed hosts, and Schema', () => {
    const scoped = Result.getOrThrow(Schema.decodeResult(Egress)({ hosts: ['.bücher.example', '93.184.216.34'], blockedNetworks: ['93.184.216.0/24'] }));
    const schema = Egress.publicOnly.schema();
    assert.strictEqual(Equal.equals(Egress.make({}), Egress.publicOnly), true);
    assert.deepStrictEqual(
        refused.filter((url) => Result.isSuccess(Egress.publicOnly.check(new URL(url)))),
        [],
    );
    assert.strictEqual(Result.isSuccess(Egress.publicOnly.check(new URL('https://hooks.example.com/in'))), true);
    assert.strictEqual(Result.isSuccess(Egress.publicOnly.check(new URL('https://93.184.216.34/in'))), true);
    assert.strictEqual(Result.isSuccess(scoped.check(new URL('https://hooks.bücher.example/in'))), true);
    assert.strictEqual(Result.isFailure(scoped.check(new URL('https://93.184.216.34/in'))), true);
    assert.strictEqual(Result.isSuccess(Schema.decodeResult(schema)('https://hooks.example.com/in')), true);
    assert.strictEqual(Result.isFailure(Schema.decodeResult(schema)('https://127.0.0.1/in')), true);
});
