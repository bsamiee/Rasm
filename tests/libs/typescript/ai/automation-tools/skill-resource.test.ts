import { assert, it } from '@effect/vitest';
import { Array, Effect, Schema, String } from 'effect';
import { Skill } from 'effect/ai';
import { FakeApplication } from '#/fake-application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeText = Schema.decodeUnknownEffect(Schema.Struct({ contents: Schema.Tuple([Schema.Struct({ mimeType: Schema.String, text: Schema.String })]) }));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('serves the guide to steps as a resource, under the name its skill has', () =>
    Effect.gen(function* () {
        const { client } = yield* FakeApplication.open();
        const { resources } = yield* client.listResources();
        const { uri, name } = yield* Effect.fromOption(Array.findFirst(resources, (resource) => String.endsWith('/SKILL.md')(resource.uri)));
        const [{ text }] = (yield* Effect.flatMap(client.readResource({ uri }), decodeText)).contents;
        const { frontmatter } = yield* Skill.fromFiles({ 'SKILL.md': text });
        assert.deepStrictEqual([frontmatter.name, uri], [name, `automation://skills/${name}/SKILL.md`]);
    }),
);
