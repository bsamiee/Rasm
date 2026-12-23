import { expect, it } from '@effect/vitest';
import { SiteCases } from '@rasm/portfolio/site/page.cases';
import { SiteState } from '@rasm/portfolio/site/state';
import { Effect, Schema } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'keeps the page of a placed document and the file of a placed video through an encode and decode of its bootstrap',
    Effect.fnUntraced(function* () {
        const { props } = SiteCases.storedPlacements;
        const bootstrap = yield* Effect.fromNullishOr(Effect.isEffect(props) ? undefined : props);
        const wire = yield* Schema.encodeEffect(SiteState.Bootstrap)(bootstrap);
        const restored = yield* Schema.decodeEffect(SiteState.Bootstrap)(wire);

        expect(wire.published.portfolio).toMatchObject({
            entries: [
                {
                    compositions: [
                        {
                            items: [
                                { kind: 'pdf', assetId: 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d', page: 2 },
                                { kind: 'video', assetId: 'b2c3d4e5-f6a7-4b8c-9d0e-1f2a3b4c5d6e', poster: { assetId: '6f1c2a4e-3b5d-4c6e-8f90-1a2b3c4d5e6f' } },
                            ],
                        },
                    ],
                },
            ],
        });
        expect(
            restored.published.portfolio.entries
                .flatMap(({ compositions }) => compositions)
                .flatMap(({ items }) => items)
                .map((item) => (item.kind === 'pdf' ? item.page : item.asset.name)),
        ).toStrictEqual([{ width: 800, height: 600, number: 2 }, 'walkthrough.mp4']);
    }),
);
