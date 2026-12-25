import { assert, it } from '@effect/vitest';
import { DiscordShardState } from '@rasm/chat/platforms/discord-shard-state';
import { ShardStateStore } from 'dfx/DiscordGateway/Shard/StateStore';
import { Effect, Layer, Logger, Option } from 'effect';
import { Persistence } from 'effect/persistence';
import { TestConsole } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const resume = { resumeUrl: 'wss://gateway.discord.gg', sequence: 41, sessionId: 'session-1' };
const offline = Effect.fail(new Persistence.PersistenceError({ message: 'store offline' }));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'keeps the session of each shard apart and forgets one alone',
    Effect.fnUntraced(
        function* () {
            const { forShard } = yield* ShardStateStore;
            const first = forShard([0, 2]);
            const sibling = forShard([1, 2]);
            yield* Effect.andThen(first.set(resume), sibling.set({ ...resume, sequence: null }));
            assert.deepStrictEqual(yield* Effect.all([first.get, sibling.get, forShard([0, 4]).get]), [Option.some(resume), Option.some({ ...resume, sequence: null }), Option.none()]);
            yield* first.clear;
            assert.deepStrictEqual(yield* Effect.all([first.get, sibling.get]), [Option.none(), Option.some({ ...resume, sequence: null })]);
        },
        Effect.provide(DiscordShardState.layer().pipe(Layer.provide(Persistence.layerMemory))),
    ),
);

it.effect(
    'lets a shard run on a store that is offline or holds something else, and says so',
    Effect.fnUntraced(function* () {
        const store = Persistence.BackingPersistence.of({ make: () => Effect.succeed({ get: (key) => (key.includes('0/2') ? Effect.succeed({ session: 'old' }) : offline), getMany: () => offline, set: () => offline, setMany: () => offline, remove: () => offline, clear: offline }) });
        const state = DiscordShardState.layer().pipe(Layer.provide(Persistence.layer), Layer.provide(Layer.succeed(Persistence.BackingPersistence, store)));
        yield* Effect.gen(function* () {
            const { forShard } = yield* ShardStateStore;
            assert.deepStrictEqual(yield* Effect.all([forShard([0, 2]).get, forShard([1, 2]).get]), [Option.none(), Option.none()]);
            yield* Effect.andThen(forShard([1, 2]).set(resume), forShard([1, 2]).clear);
        }).pipe(Effect.provide([state, Logger.layer([Logger.consoleLogFmt])]));
        assert.strictEqual((yield* TestConsole.logLines).length, 4);
    }),
);
