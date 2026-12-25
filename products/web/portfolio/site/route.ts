import { Schema } from 'effect';
import { Route } from 'effect/ui';
import { Portfolio } from '#/model/portfolio';

// --- [TYPES] ---------------------------------------------------------------------------

type Entry = (typeof Portfolio.Entry)['Type'];

const routes = Route.union({
    Work: Route.make('/', {
        search: { project: Schema.optional(Portfolio.Entry.fields.id), composition: Schema.optional(Portfolio.Composition.fields.id), overview: Schema.optional(Schema.Literal('true')), picture: Schema.optional(Schema.Literals(['hero', 'first', 'second'])), edit: Schema.optional(Schema.Literal('true')) },
    }),
    NotFound: Route.make('/*'),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const SiteRoute = Object.assign(routes, {
    anchor: ({ id }: Pick<Entry, 'id'>) => `entry-${id}`,
    entry: ({ id }: Pick<Entry, 'id'>, composition: (typeof Portfolio.Composition)['Type']['id'] | undefined) => `${routes.Work.href({ search: { project: id, composition } })}#${SiteRoute.anchor({ id })}`,
    heading: ({ id }: Pick<Entry, 'id'>) => `chapter-${id}`,
    fromFragment: (hash: string) => routes.parse(`${routes.Work.href()}?${hash.replace('#entry-', '#project=').slice(1)}`),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SiteRoute };
