import { text } from 'node:stream/consumers';
import { fileURLToPath } from 'node:url';
import { vitestConfig } from '@rasm/testing/vitest';
import { Array, Effect, Formatter, MutableHashMap, Option } from 'effect';
import type { Plugin } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const collector: Plugin = {
    name: 'otlp-collector',
    configureServer: ({ middlewares }) => {
        const received = MutableHashMap.empty<string, readonly object[]>();
        middlewares.use('/otlp', (request, response) => {
            const { url = '', method, headers } = request;
            const [, page = '', ...path] = url.split('/');
            const answer = Effect.map(
                Effect.promise(() => text(request)),
                (body) => {
                    const held = Option.getOrElse(MutableHashMap.get(received, page), Array.empty<object>);
                    MutableHashMap.set(received, page, method === 'GET' ? held : [...held, { path: path.join('/'), headers, body }]);
                    response.setHeader('content-type', 'application/json').end(Formatter.formatJson(method === 'GET' ? held : {}));
                },
            );
            Effect.runFork(answer);
        });
    },
};

// --- [COMPOSITION] ---------------------------------------------------------------------

export default vitestConfig(import.meta.dirname, { projects: { browser: { plugins: [collector], resolve: { alias: { '@opentelemetry/api': fileURLToPath(import.meta.resolve('@opentelemetry/api')) } } } } });
