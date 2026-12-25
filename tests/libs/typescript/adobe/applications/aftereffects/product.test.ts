import { assert, it } from '@effect/vitest';
import { AfterEffectsProduct } from '@rasm/aftereffects/product.node';
import { Effect } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect('ships a class of each page that documents a member, and none of the overview', () =>
    Effect.map(AfterEffectsProduct.declarations(), ({ index }) => {
        assert.includeMembers([...index.classes], ['Application', 'CompItem', 'ImportOptions', 'Property', 'RenderQueue']);
        assert.isEmpty(index.classes.filter((name) => name.includes(' ')));
    }),
);
