import { buffer } from 'node:stream/consumers';
import { fileURLToPath } from 'node:url';
import { vitestConfig } from '@rasm/testing/vitest/config';
import { Array, Effect, Formatter, MutableHashMap, Option, Result, Schema, Struct } from 'effect';
import { ProtobufDescriptor, ProtobufMessage } from 'effect/protobuf';
import type { Plugin } from 'vite';

// --- [VALUES] --------------------------------------------------------------------------

const nested = (name: string, number: number, type_name: string, label: 1 | 3 = 3) => ({ name, number, label, type: 11 as const, type_name });
const otlp = ProtobufDescriptor.make([
    {
        name: 'metrics.proto',
        syntax: 'proto3',
        message_type: [
            { name: 'Request', field: [nested('resources', 1, '.Resource')] },
            { name: 'Resource', field: [nested('scopes', 2, '.Scope')] },
            { name: 'Scope', field: [nested('metrics', 2, '.Metric')] },
            { name: 'Metric', field: [{ name: 'name', number: 1, label: 1, type: 9 }, nested('sum', 7, '.Sum', 1)] },
            { name: 'Sum', field: [nested('points', 1, '.Point')] },
            { name: 'Point', field: [{ name: 'value', number: 4, label: 1, type: 1 }] },
        ],
    },
]);

// --- [TYPES] ---------------------------------------------------------------------------

const Metrics = Schema.Struct({ resources: Schema.Struct({ scopes: Schema.Struct({ metrics: Schema.Struct({ name: Schema.String, sum: Schema.optionalKey(Schema.Struct({ points: Schema.Struct({ value: Schema.Finite }).pipe(Schema.Array) })) }).pipe(Schema.Array) }).pipe(Schema.Array) }).pipe(Schema.Array) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const readCounts = (body: Uint8Array) =>
    Result.gen(function* () {
        const request = yield* Result.fromNullishOr((yield* otlp).getMessage('Request'), () => 'no message Request');
        const { resources } = yield* Schema.decodeUnknownResult(Metrics)(yield* ProtobufMessage.decode(request)(body));
        const metrics = resources.flatMap(({ scopes }) => scopes.flatMap(Struct.get('metrics')));
        return metrics.flatMap(({ name, sum }) => (sum?.points ?? []).filter(({ value }) => value !== 0).map(({ value }) => ({ name, value })));
    });

const collector: Plugin = {
    name: 'otlp-collector',
    configureServer: ({ middlewares }) => {
        const received = MutableHashMap.empty<string, readonly object[]>();
        middlewares.use('/otlp', (request, response) => {
            const { url = '', method, headers } = request;
            const [, page = '', ...path] = url.split('/');
            const answer = Effect.map(
                Effect.promise(() => buffer(request)),
                (body) => {
                    const payloads = Option.getOrElse(MutableHashMap.get(received, page), Array.empty<object>);
                    const counts = path.at(-1) === 'metrics' ? Result.getOrThrow(readCounts(body)) : [];
                    MutableHashMap.set(received, page, method === 'GET' ? payloads : [...payloads, { path: path.join('/'), headers, body: body.toString('utf-8'), counts }]);
                    response.setHeader('content-type', 'application/json').end(Formatter.formatJson(method === 'GET' ? payloads : {}));
                },
            );
            Effect.runFork(answer);
        });
    },
};

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig(import.meta.dirname, { projects: { browser: { plugins: [collector], resolve: { alias: { '@opentelemetry/api': fileURLToPath(import.meta.resolve('@opentelemetry/api')) } } } } });
