import { expect, it } from '@effect/vitest';
import { SiteCases } from '@rasm/portfolio/site/page.cases';
import { SiteState } from '@rasm/portfolio/site/state';
import { Effect, Option, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'keeps the page of a placed document and the file of a placed video through an encode and decode of its bootstrap',
    Effect.fnUntraced(function* () {
        const bootstrap = yield* Effect.fromOption(Option.liftPredicate(SiteCases.storedPlacements.props, (value): value is typeof SiteState.Bootstrap.Type => !Effect.isEffect(value)));
        const roundTripped = yield* Schema.encodeEffect(SiteState.Bootstrap)(bootstrap).pipe(Effect.flatMap(Schema.decodeUnknownEffect(SiteState.Bootstrap)));

        expect(
            roundTripped.published.portfolio.entries
                .flatMap(({ compositions }) => compositions)
                .flatMap(({ items }) => items)
                .map((item) => (item.kind === 'pdf' ? item.page : item.asset.name)),
        ).toStrictEqual([{ width: 800, height: 600, number: 2 }, 'walkthrough.mp4']);
    }),
);
