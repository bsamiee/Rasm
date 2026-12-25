import { Schema } from 'effect';
import { Route } from 'effect/ui';
import { Portfolio, PortfolioComposition } from '#/model/portfolio';

// --- [TYPES] ---------------------------------------------------------------------------

type Entry = (typeof Portfolio.Entry)['Type'];

const routes = Route.union({ Work: Route.make('/', { search: { project: Schema.optional(Portfolio.Entry.fields.id), composition: Schema.optional(PortfolioComposition.fields.id), overview: Schema.optional(Schema.Literal('true')), edit: Schema.optional(Schema.Literal('true')) } }), NotFound: Route.make('/*') });

// --- [COMPOSITION] ---------------------------------------------------------------------

const SiteRoute = Object.assign(routes, {
    anchor: ({ id }: Pick<Entry, 'id'>) => `entry-${id}`,
    entry: ({ id }: Pick<Entry, 'id'>, composition: PortfolioComposition['id'] | undefined) => `${routes.Work.href({ search: { project: id, composition } })}#${SiteRoute.anchor({ id })}`,
    heading: ({ id }: Pick<Entry, 'id'>) => `chapter-${id}`,
    fromFragment: (hash: string) => routes.parse(`${routes.Work.href()}?${hash.replace('#entry-', '#project=').slice(1)}`),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SiteRoute };
