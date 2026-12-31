import { Schema } from 'effect';
import { Route } from 'effect/ui';
import { Portfolio } from '#/model/portfolio';

// --- [VALUES] --------------------------------------------------------------------------

const slots = ['first', 'second'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const project = Portfolio.Entry.fields.id;
const composition = Portfolio.Composition.fields.id;
const flag = Schema.optional(Schema.Literal('true'));

const routes = Route.union({ Work: Route.make('/', { search: { project: Schema.optional(project), composition: Schema.optional(composition), overview: flag, picture: Schema.optional(Schema.Literals(['hero', ...slots])), edit: flag } }), NotFound: Route.make('/*') });
const selection = { project, composition: routes.routes.Work.search.composition };

// --- [COMPOSITION] ---------------------------------------------------------------------

const SiteRoute = Object.assign(routes, {
    navigation: { SelectedComposition: selection, OpenedContactSheet: selection, OpenedPicture: { ...selection, slot: Schema.Int }, ClosedLayer: {} },
    slots,
    anchor: (id: typeof project.Type) => `entry-${id}`,
    entry: (id: typeof project.Type, selected: typeof composition.Type | undefined) => `${routes.Work.href({ search: { project: id, composition: selected } })}#${SiteRoute.anchor(id)}`,
    heading: (id: typeof project.Type) => `chapter-${id}`,
    fromFragment: (hash: string) => routes.parse(`${routes.Work.href()}?${hash.replace('#entry-', '#project=').slice(1)}`),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { SiteRoute };
