import { RecordFields } from '@rasm/records/fields';
import { FilterBar } from '@rasm/web-ui/collections/filter-bar';
import { CollectionQuery } from '@rasm/web-ui/collections/query';
import { QueryKey } from '@rasm/web-ui/collections/query-key';
import { Localized } from '@rasm/web-ui/localized';
import { DateTime, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Project = Schema.Struct({ name: Schema.String, phase: Schema.Literals(['design', 'built']), area: Schema.optionalKey(Schema.Finite), opened: Schema.DateTimeUtcFromString, isPublic: Schema.Boolean });

const Message = UiSchema.TaggedEnum({ Queried: { query: CollectionQuery } });
const Props = Schema.Struct({ query: Schema.optionalKey(CollectionQuery), language: Schema.optionalKey(Schema.String), isShared: Schema.optionalKey(Schema.Boolean), timeZone: Schema.optionalKey(Schema.TimeZone) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatJson = Schema.encodeUnknownSync(Schema.fromJsonString(Schema.Unknown));

// --- [FIXTURES] ------------------------------------------------------------------------

const fields = RecordFields(Project, { phase: { options: { design: 'Design', built: 'Built' } }, area: { title: 'Area' }, isPublic: { title: 'Public' } });

const Provider = Html.component({ name: 'Collection', model: Schema.Struct({ query: CollectionQuery }), message: Message, shares: { key: QueryKey, value: ({ model }) => model.query, schema: CollectionQuery, receives: ['Queried'] } }).make({
    init: () => ({ query: CollectionQuery.empty }),
    update: { Queried: ($, { query }) => $.set({ query }) },
    parts: (_p, { query }) => ({ query }),
});

const Region = Html.component({ name: 'FilterRegion', props: Props, model: Schema.Struct({ query: CollectionQuery }), message: Message, reads: Localized.reads }).make({
    init: ({ props: { query = CollectionQuery.empty } }) => ({ query }),
    update: { Queried: ($, { query }) => $.set({ query }) },
    view: (h, model) => {
        const { timeZone = DateTime.zoneMakeOffset(0) } = h.props;
        const drawRequest = (query: CollectionQuery) => h.output.attr('aria-label', 'Request').children(formatJson(query.request.where ?? null));
        return h.props.isShared === true
            ? Provider(h, { view: ({ query }) => h.div.children(FilterBar(h, { schema: Project, fields, query, timeZone }), drawRequest(query)) })
            : h.div.children(FilterBar(h, { schema: Project, fields, query: model.query, timeZone, onQuery: (query) => Message.Queried({ query }) }), drawRequest(model.query));
    },
});

const Page = Html.component({ name: 'FilterPage', props: Props, model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { language = 'en', ...props } = h.props;
        return Localized(h, { props: { locale: new Intl.Locale(language) }, view: ({ lang, dir }) => h.div.attrs({ lang, dir }).children(Region(h, { props })) });
    },
});

const query = CollectionQuery.empty.with({
    match: 'any',
    conditions: [
        { field: 'phase', rule: ['design', 'built'] },
        { field: 'area', rule: { gte: 1200, lte: 1500 } },
        { field: 'opened', rule: { gte: '2026-03-01T00:00:00.000Z' }, paused: true },
        { field: 'area', rule: { not: [null] } },
    ],
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const FilterBarCases = Case.make(Page, { empty: { props: Props.make({}) }, shared: { props: Props.make({ isShared: true }) }, filled: { props: Props.make({ query }) }, persian: { props: Props.make({ query, language: 'fa', timeZone: DateTime.zoneMakeNamedUnsafe('Asia/Tehran') }) } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { FilterBarCases };
