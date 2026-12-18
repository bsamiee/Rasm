import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import type { CloudEventError } from '@rasm/cloudevents/errors';
import { CloudEvent } from '@rasm/cloudevents/event';
import { Extension } from '@rasm/cloudevents/extension';
import { DateTime, Option, Result } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const event = CloudEvent.make({ id: 'evt-17', source: '/orders', type: 'com.example.order', extensions: { region: 'west' } });

// --- [COMPOSITION] ---------------------------------------------------------------------

it.each([
    { extension: Extension.DistributedTracing, values: { traceparent: '00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01', tracestate: 'vendor=value' } },
    { extension: Extension.Partitioning, values: { partitionkey: 'tenant-9' } },
    { extension: Extension.Sequence, values: { sequence: '12', sequencetype: 'Integer' } },
    { extension: Extension.Sampling, values: { sampledrate: 1 } },
    { extension: Extension.Dataref, values: { dataref: 'https://storage.example/payloads/9' } },
    { extension: Extension.ExpiryTime, values: { expirytime: DateTime.makeUnsafe('2026-06-01T12:00:00.000Z') } },
    { extension: Extension.RecordedTime, values: { recordedtime: DateTime.makeUnsafe('2026-06-01T11:59:59.500Z') } },
    { extension: Extension.Correlation, values: { correlationid: 'request-9', causationid: 'evt-2' } },
    { extension: Extension.Severity, values: { severitynumber: 0, severitytext: 'INFO' } },
    { extension: Extension.AuthContext, values: { authtype: 'bearer', authid: 'svc-1' } },
])('adds, reads and strips $values beside an unrelated attribute', ({ extension, values }) => {
    const additions = Result.getOrThrow(extension.encode(values));
    assert.deepStrictEqual(additions, values);
    const enriched = Result.getOrThrow(event.with({ extensions: { ...event.extensions, ...additions } }));
    assert.deepStrictEqual(Result.getOrThrow<unknown, CloudEventError>(extension.read(enriched)), values);
    assertSome(Result.getOrThrow<Option.Option<unknown>, CloudEventError>(extension.readOptional(enriched)), values);
    assert.deepStrictEqual(Result.getOrThrow(extension.strip(enriched)).extensions, { region: 'west' });
    extension.readOptional(event).pipe(Result.getOrThrow<Option.Option<unknown>, CloudEventError>, assertNone);
});

it('reads an extension timestamp carried as RFC 3339 text', () => {
    const received = Result.getOrThrow(event.with({ extensions: { expirytime: '2026-06-01T14:00:00+02:00' } }));
    assert.deepStrictEqual(Result.getOrThrow(Extension.ExpiryTime.read(received)), { expirytime: DateTime.makeUnsafe('2026-06-01T12:00:00.000Z') });
});

it.each([
    { extension: Extension.DistributedTracing, extensions: { tracestate: 'vendor=value' }, subject: 'traceparent,tracestate' },
    { extension: Extension.Sampling, extensions: { sampledrate: 0 }, subject: 'sampledrate' },
    { extension: Extension.Correlation, extensions: { correlationid: '' }, subject: 'correlationid,causationid' },
    { extension: Extension.Severity, extensions: { severitynumber: -1 }, subject: 'severitynumber,severitytext' },
    { extension: Extension.AuthContext, extensions: { authid: 'principal' }, subject: 'authtype,authid,authclaims' },
])('refuses malformed or partial $subject rather than treating it as absent', ({ extension, extensions, subject }) => {
    const malformed = Result.getOrThrow(event.with({ extensions }));
    const failure = extension.readOptional(malformed).pipe(Result.getFailure<unknown, CloudEventError>, Option.getOrThrow);
    assert.strictEqual(failure.reason._tag, 'Malformed');
    assert.strictEqual(failure.subject, subject);
});

it('replaces a whole extension, dropping an optional attribute the new value leaves out', () => {
    const original = Result.getOrThrow(event.with({ extensions: { region: 'west', sequence: '14', sequencetype: 'Integer' } }));
    const updated = Result.getOrThrow(Extension.Sequence.write({ sequence: 'opaque-15' })(original));
    assert.deepStrictEqual(updated.extensions, { region: 'west', sequence: 'opaque-15' });
    assert.deepStrictEqual(original.extensions, { region: 'west', sequence: '14', sequencetype: 'Integer' });
});

it('requires at least one correlation attribute when encoding the extension', () => {
    const failure = Extension.Correlation.encode({}).pipe(Result.getFailure, Option.getOrThrow);
    assert.strictEqual(failure.reason._tag, 'Malformed');
    assert.strictEqual(failure.subject, 'correlationid,causationid');
});
