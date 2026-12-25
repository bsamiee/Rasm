import { assert, it } from '@effect/vitest';
import { Array, Effect, Formatter, Ref, Result } from 'effect';
import { FakeApplication } from '#/fake-application';

// --- [FIXTURES] ------------------------------------------------------------------------

const { installation, instance, open } = FakeApplication;
const noEntries = { reports: [], samples: [], logs: [], unified: Result.succeed([]), unreadable: [] };

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('parses structured diagnostic lines and preserves invalid JSON or invalid record data verbatim', () =>
    Effect.gen(function* () {
        const structured = { timestamp: '2026-01-01T00:02:03.000Z', severity_text: 'INFO', body: 'brush created', attributes: { size: 17 } };
        const wrongShape = '{"timestamp":17,"body":"not a diagnostic record"}';
        const raw = 'brush engine initialized';
        const requests = yield* Ref.make<readonly unknown[]>([]);
        const serverLogFolders = [{ url: new URL('file:///synthetic/logs'), glob: '*.log' }] as const;
        const { call } = yield* open({
            toolkit: { serverLogFolders },
            client: {
                diagnostics: (query) =>
                    Ref.update(requests, Array.append(query)).pipe(
                        Effect.as({
                            ...noEntries,
                            logs: [
                                { file: 'engine.log', text: Formatter.formatJson(structured) },
                                { file: 'engine.log', text: wrongShape },
                                { file: 'startup.log', text: raw },
                            ],
                        }),
                    ),
            },
        });
        const { value } = yield* call('diagnostics', { limit: 17, find: 'brush' });
        assert.deepStrictEqual(value['logs'], [
            { file: 'engine.log', entry: structured },
            { file: 'engine.log', entry: wrongShape },
            { file: 'startup.log', entry: raw },
        ]);
        assert.deepStrictEqual(yield* Ref.get(requests), [{ limit: 17, find: 'brush', folders: serverLogFolders }]);
    }),
);

it.effect('queries an application with its running instance and configured log folders, omitting instance when stopped', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly unknown[]>([]);
        const folders = [{ url: new URL('file:///Users/artist/Library/Logs/Sketchbook'), glob: '*.txt' }] as const;
        const { call, list } = yield* open({ toolkit: { logFolders: ({ url }) => Effect.succeed(url.href === installation.url.href ? folders : []) }, client: { diagnostics: (query) => Ref.update(requests, Array.append(query)).pipe(Effect.as(noEntries)) } });
        const read = call('diagnostics', { application: 'Sketchbook', limit: 10, find: 'brush' });
        yield* read;
        yield* list([]);
        yield* read;
        assert.deepStrictEqual(yield* Ref.get(requests), [
            { limit: 10, find: 'brush', application: { url: installation.url, instance: instance.instance }, folders },
            { limit: 10, find: 'brush', application: { url: installation.url }, folders },
        ]);
    }),
);
