import { matchesGlob } from 'node:path';
import { assert, it } from '@effect/vitest';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationError } from '@rasm/macos-automation/errors';
import type { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Array, Effect, Formatter, Ref, Result } from 'effect';
import { FakeApplication } from '#/fake-application';

// --- [FIXTURES] ------------------------------------------------------------------------

const { installation, instance, open } = FakeApplication;
const noEntries = { reports: [], samples: [], logs: [], unified: Result.succeed([]), unreadable: [] };

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('parses structured diagnostic lines and preserves invalid JSON or invalid record data verbatim', () =>
    Effect.gen(function* () {
        const structured = { timestamp: '2026-01-01T00:02:03.000Z', severity_text: 'INFO', body: 'brush created', trace_id: '0af7651916cd43dd8448eb211c80319c', span_id: 'b7ad6b7169203331', attributes: { size: 17 } };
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
        const { value } = yield* call('inspect', { diagnostics: { limit: 17, find: 'brush' } });
        assert.deepInclude(value['diagnostics'], {
            logs: [
                { file: 'engine.log', entry: structured },
                { file: 'engine.log', entry: wrongShape },
                { file: 'startup.log', entry: raw },
            ],
        });
        assert.deepStrictEqual(yield* Ref.get(requests), [{ limit: 17, find: 'brush', folders: serverLogFolders }]);
    }),
);

it.effect('reads the log of the server with its rotated files, and no report beside them', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly (typeof AutomationRpcs.Diagnostics.payloadSchema.Type)[]>([]);
        const { call } = yield* open({ toolkit: { serverLogFolders: [{ url: new URL('file:///synthetic/logs') }] }, client: { diagnostics: (query) => Ref.update(requests, Array.append(query)).pipe(Effect.as(noEntries)) } });
        yield* call('inspect', { diagnostics: {} });
        const globs = (yield* Ref.get(requests)).flatMap(({ folders }) => folders.map(({ glob = '*' }) => glob));
        assert.deepStrictEqual(
            ['server.log', 'server.log.1', 'server.log.7', 'server.report.json'].filter((file) => globs.some((glob) => matchesGlob(file, glob))),
            ['server.log', 'server.log.1', 'server.log.7'],
        );
    }),
);

it.effect('keeps an exact process for diagnostics after exit and retains native failures when a log folder fails', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly unknown[]>([]);
        const folders = [{ url: new URL('file:///Users/artist/Library/Logs/Sketchbook'), glob: '*.txt' }] as const;
        const unreadable = AutomationError.of({ _tag: 'absent' }, 'log folder');
        const unread = AutomationError.of({ _tag: 'invalidReply' }, 'sample');
        const stopped = yield* Ref.make(false);
        const { call, list } = yield* open({ toolkit: { logFolders: () => Ref.get(stopped).pipe(Effect.flatMap((failed) => (failed ? unreadable : Effect.succeed(folders)))) }, client: { diagnostics: (query) => Ref.update(requests, Array.append(query)).pipe(Effect.as({ ...noEntries, unreadable: [unread] })) } });
        const read = call('inspect', { diagnostics: { application: 'Sketchbook', limit: 10, find: 'brush' } });
        yield* read;
        yield* list([]);
        yield* read;
        yield* list([Instance.Watched.make({ ...instance, instance: Instance.fields.instance.make('123@999') })]);
        yield* Ref.set(stopped, true);
        const { value } = yield* call('inspect', { diagnostics: { application: instance.instance, limit: 10, find: 'brush' } });
        assert.deepInclude(value['diagnostics'], {
            unreadable: [
                { _tag: 'AutomationError', reason: 'absent', values: [], message: 'log folder absent' },
                { _tag: 'AutomationError', reason: 'invalidReply', values: [], message: 'sample invalid reply' },
            ],
        });
        assert.deepStrictEqual(yield* Ref.get(requests), [
            { limit: 10, find: 'brush', application: { url: installation.url, instance: instance.instance }, folders },
            { limit: 10, find: 'brush', application: { url: installation.url }, folders },
            { limit: 10, find: 'brush', application: { url: installation.url, instance: instance.instance }, folders: [] },
        ]);
    }),
);
