import { assert, it } from '@effect/vitest';
import { Diagnostics } from '@rasm/automation-tools/handlers/diagnostics';
import { DateTime, Effect, Ref, Result } from 'effect';
import { Fixtures } from '#/synthetic-application';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { fixture } = Fixtures;

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('parses structured diagnostic lines and preserves invalid JSON or invalid record data verbatim', () =>
    Effect.gen(function* () {
        const structured = '{"timestamp":"2026-01-01T00:02:03Z","severity_text":"INFO","body":"brush created","attributes":{"size":17}}';
        const wrongShape = '{"timestamp":17,"body":"not a diagnostic record"}';
        const raw = 'brush engine initialized';
        const requests = yield* Ref.make<readonly unknown[]>([]);
        const { run } = yield* fixture({
            client: {
                diagnostics: (query) =>
                    Ref.update(requests, (held) => [...held, query]).pipe(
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
        const { value } = yield* run(Diagnostics.run({ limit: 17, find: 'brush' }));
        assert.deepStrictEqual(value.logs, [
            { file: 'engine.log', entry: { timestamp: DateTime.makeUnsafe('2026-01-01T00:02:03Z'), severity_text: 'INFO', body: 'brush created', attributes: { size: 17 } } },
            { file: 'engine.log', entry: wrongShape },
            { file: 'startup.log', entry: raw },
        ]);
        assert.deepStrictEqual(yield* Ref.get(requests), [{ limit: 17, find: 'brush', folders: [{ url: new URL('file:///synthetic/logs'), glob: '*.log' }] }]);
    }),
);
