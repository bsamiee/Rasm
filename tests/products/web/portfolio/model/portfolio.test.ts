import { expect, it } from '@effect/vitest';
import { Portfolio } from '@rasm/portfolio/model/portfolio';
import { Effect, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('normalizes stored blanks when encoding Portfolio', () =>
    Effect.gen(function* () {
        const jointsId = Portfolio.Entry.fields.id.make('0a9b8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d');
        const encodedPortfolio = yield* Schema.encodeEffect(Portfolio)(Portfolio.make({ name: ' Studio Rasm ', introduction: '  ', entries: [Portfolio.Entry.make({ id: jointsId, kind: 'study', title: 'Timber Joints ' })] }));

        expect(encodedPortfolio).toStrictEqual({ name: 'Studio Rasm', entries: [{ id: jointsId, kind: 'study', title: 'Timber Joints', compositions: [] }] });
    }),
);
