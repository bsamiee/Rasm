import { assert, it } from '@effect/vitest';
import { diagnostics } from '@rasm/automation-tools/handlers/diagnostics';
import { Integration } from '@rasm/automation-tools/integration';
import { Array, DateTime, Effect, Ref, Result, SubscriptionRef } from 'effect';
import { SyntheticApplication } from '#/synthetic-application';

// --- [FIXTURES] ------------------------------------------------------------------------

const { installation, instance, open } = SyntheticApplication;

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('parses structured diagnostic lines and preserves invalid JSON or invalid record data verbatim', () =>
    Effect.gen(function* () {
        const structured = '{"timestamp":"2026-01-01T00:02:03Z","severity_text":"INFO","body":"brush created","attributes":{"size":17}}';
        const wrongShape = '{"timestamp":17,"body":"not a diagnostic record"}';
        const raw = 'brush engine initialized';
        const requests = yield* Ref.make<readonly unknown[]>([]);
        const { run } = yield* open({
            client: {
                diagnostics: (query) =>
                    Ref.update(requests, Array.append(query)).pipe(
                        Effect.as({
                            reports: [],
                            samples: [],
                            logs: [
                                { file: 'engine.log', text: structured },
                                { file: 'engine.log', text: wrongShape },
                                { file: 'startup.log', text: raw },
                            ],
                            unified: Result.succeed([]),
                            unreadable: [],
                        }),
                    ),
            },
        });
        const { value } = yield* run(diagnostics({ limit: 17, find: 'brush' }));
        assert.deepStrictEqual(value.logs, [
            { file: 'engine.log', entry: { timestamp: DateTime.makeUnsafe('2026-01-01T00:02:03Z'), severity_text: 'INFO', body: 'brush created', attributes: { size: 17 } } },
            { file: 'engine.log', entry: wrongShape },
            { file: 'startup.log', entry: raw },
        ]);
        assert.deepStrictEqual(yield* Ref.get(requests), [{ limit: 17, find: 'brush', folders: [{ url: new URL('file:///synthetic/logs'), glob: '*.log' }] }]);
    }),
);

it.effect('queries an application with its running instance and configured log folders, omitting instance when stopped', () =>
    Effect.gen(function* () {
        const requests = yield* Ref.make<readonly unknown[]>([]);
        const appLogs = [{ url: new URL('file:///Users/artist/Library/Logs/Sketchbook'), glob: '*.txt' }] as const;
        const { run, running } = yield* open({ client: { diagnostics: (query) => Ref.update(requests, Array.append(query)).pipe(Effect.as({ reports: [], samples: [], logs: [], unified: Result.succeed([]), unreadable: [] })) } });
        const read = run(diagnostics({ application: 'Sketchbook', limit: 10, find: 'brush' }).pipe(Effect.provideService(Integration, { ...Integration.defaultValue(), logs: ({ url }) => Effect.succeed(url.href === installation.url.href ? appLogs : []) })));
        yield* read;
        yield* SubscriptionRef.set(running, []);
        yield* read;
        assert.deepStrictEqual(yield* Ref.get(requests), [
            { limit: 10, find: 'brush', application: { url: installation.url, instance: instance.instance }, folders: appLogs },
            { limit: 10, find: 'brush', application: { url: installation.url }, folders: appLogs },
        ]);
    }),
);
