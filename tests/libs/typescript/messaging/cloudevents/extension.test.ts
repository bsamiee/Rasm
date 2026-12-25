import { assert, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { ProtocolBinding } from '@rasm/cloudevents/bindings/protocol';
import type { CloudEventError } from '@rasm/cloudevents/errors';
import { CloudEvent } from '@rasm/cloudevents/event';
import { Extension } from '@rasm/cloudevents/extension';
import { Array, DateTime, Option, Result, Struct } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const event = CloudEvent.make({ id: 'evt-17', source: '/orders', type: 'com.example.order', extensions: { region: 'west' } });

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    [Extension.DistributedTracing, Extension.DistributedTracing.write({ traceparent: '00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01', tracestate: 'vendor=value' })],
    [Extension.SampledRate, Extension.SampledRate.write({ sampledrate: 1 })],
    [Extension.Dataref, Extension.Dataref.write({ dataref: 'https://storage.example/payloads/9' })],
    [Extension.RecordedTime, Extension.RecordedTime.write({ recordedtime: DateTime.makeUnsafe('2026-06-01T11:59:59.500Z') })],
    [Extension.Correlation, Extension.Correlation.write({ correlationid: 'request-9', causationid: 'evt-2' })],
    [Extension.Severity, Extension.Severity.write({ severitynumber: 0, severitytext: 'INFO' })],
    [Extension.Deprecation, Extension.Deprecation.write({ deprecated: true, deprecationsunset: DateTime.makeUnsafe('2027-01-01T00:00:00.000Z') })],
    [Extension.Descriptor, Extension.Descriptor.write({ describedby: 'HTTPS://registry.example/descriptors/pump7?v=2' })],
    [Extension.OpcUa, Extension.OpcUa.write({ opcuastatus: -2_147_483_648 })],
    [Extension.Verifiability, Extension.Verifiability.write({ dssematerial: Uint8Array.of(0, 255, 16) })],
] as const)('reads extension %# back from typed and from text attributes, then omits it alone', (extension, write) => {
    const outgoing = Result.getOrThrow(write(event));
    const incoming = Result.flatMap(ProtocolBinding.http.encode(outgoing), ({ headers }) => ProtocolBinding.http.decode({ headers })).pipe(Result.getOrThrow, Array.getUnsafe(0));
    assert.notDeepEqual(outgoing.extensions, event.extensions);
    [outgoing, incoming].map((carrier) => assertSome(Result.getOrThrow<Option.Option<unknown>, CloudEventError>(extension.read(carrier)), Struct.omit(outgoing.extensions, ['region'])));
    assert.deepStrictEqual(Result.getOrThrow(extension.omit(incoming)).extensions, event.extensions);
});

it('reads an event without an extension as absent', () => {
    assert.deepStrictEqual(Extension.SampledRate.read(event), Result.succeedNone);
});

it.each([
    { extension: Extension.DistributedTracing, extensions: { tracestate: 'vendor=value' }, subject: 'traceparent,tracestate' },
    { extension: Extension.SampledRate, extensions: { sampledrate: 0 }, subject: 'sampledrate' },
    { extension: Extension.Correlation, extensions: { correlationid: '' }, subject: 'correlationid,causationid' },
    { extension: Extension.Severity, extensions: { severitynumber: -1 }, subject: 'severitynumber,severitytext' },
    { extension: Extension.Descriptor, extensions: { describedby: 'https://registry.example/descriptors/pump7#v2' }, subject: 'describedby' },
    { extension: Extension.Descriptor, extensions: { describedby: 'urn:example:pump7' }, subject: 'describedby' },
    { extension: Extension.AuthContext, extensions: { authid: 'principal' }, subject: 'authtype,authid,authclaims' },
])('refuses malformed or partial $subject rather than treating it as absent', ({ extension, extensions, subject }) => {
    const malformed = Result.getOrThrow(event.with({ extensions }));
    const failure = extension.read(malformed).pipe(Result.getFailure<unknown, CloudEventError>, Option.getOrThrow);
    assert.strictEqual(failure.reason._tag, 'Malformed');
    assert.strictEqual(failure.subject, subject);
});

it('replaces a whole extension, dropping an optional attribute the new value leaves out', () => {
    const original = Result.getOrThrow(event.with({ extensions: { region: 'west', sequence: '14', sequencetype: 'Integer' } }));
    const updated = Result.getOrThrow(Extension.Sequence.write({ sequence: 'opaque-15' })(original));
    assert.deepStrictEqual(updated.extensions, { region: 'west', sequence: 'opaque-15' });
    assert.deepStrictEqual(original.extensions, { region: 'west', sequence: '14', sequencetype: 'Integer' });
});

it('refuses to write a correlation without an identifier', () => {
    const failure = Extension.Correlation.write({})(event).pipe(Result.getFailure, Option.getOrThrow);
    assert.deepStrictEqual([failure.reason._tag, failure.subject], ['Malformed', 'correlationid,causationid']);
});
