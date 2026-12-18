import { expect, it } from '@effect/vitest';
import { SiteCases } from '@rasm/portfolio/site/page.cases';
import { SiteState } from '@rasm/portfolio/site/state';
import { Effect, Option, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readProps = (props: (typeof SiteCases)[keyof typeof SiteCases]['props']) => Option.getOrThrow(Option.liftPredicate(props, (value): value is typeof SiteState.Bootstrap.Type => !Effect.isEffect(value)));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('round-trips placements through Bootstrap schema', () =>
    Effect.gen(function* () {
        const roundTripped = yield* Schema.encodeEffect(SiteState.Bootstrap)(readProps(SiteCases.storedPlacements.props)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(SiteState.Bootstrap)));

        expect(
            roundTripped.published.portfolio.entries
                .flatMap(({ compositions }) => compositions)
                .flatMap(({ items }) => items)
                .map((item) => (item.kind === 'pdf' ? item.page : item.asset.name)),
        ).toStrictEqual([{ width: 800, height: 600, number: 2 }, 'walkthrough.mp4']);
    }),
);
