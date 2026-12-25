import { FeedbackProgress } from '@rasm/web-ui/feedback/progress';
import { Steps } from '@rasm/web-ui/feedback/steps';
import { type Localized, LocaleProvider } from '@rasm/web-ui/localization';
import { DateTime, Schema, Struct } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Pressed: { id: Schema.String } });

type H = Localized<typeof Message.Type>;

// --- [FIXTURES] ------------------------------------------------------------------------

const since = DateTime.makeUnsafe('2026-12-25T08:00:00Z');

const timeAfter = (seconds: number) => DateTime.add(since, { seconds });

const views = {
    progress: (h: H) =>
        h.div.style({ display: 'grid', gap: '16px', inlineSize: '320px' }).children(
            FeedbackProgress(h, { label: 'Upload', value: 0.42, status: '4 of 10 files', cancel: Message.Pressed({ id: 'cancel' }) }),
            FeedbackProgress(h, { label: 'Reading file', value: null }),
            FeedbackProgress(h, { label: 'Second of two equal names', value: null }),
            FeedbackProgress(h, { label: 'Second of two equal names', value: null }),
            FeedbackProgress(h, {
                label: 'Disk',
                role: 'meter',
                value: 94,
                maximum: 100,
                thresholds: [
                    { value: 90, tone: 'danger' },
                    { value: 75, tone: 'warning' },
                ],
                stale: true,
            }),
            FeedbackProgress(h, { label: 'Render', value: 0.7, presentation: 'ring' }),
            FeedbackProgress(h, { label: 'Sync', value: 0.1, labels: 'inline' }),
            FeedbackProgress(h, {
                label: 'Storage',
                value: [
                    { id: 'pictures', label: 'Pictures', value: 1 },
                    { id: 'films', label: 'Films', value: 1, tone: 'success' },
                    { id: 'sheets', label: 'Sheets', value: 1, tone: 'warning' },
                ],
            }),
            FeedbackProgress(h, { label: 'Quota', value: [{ id: 'used', label: 'Used', value: 140 }], maximum: 100 }),
        ),
    steps: (h: H) =>
        h.div.style({ display: 'grid', gap: '16px' }).children(
            Steps(h, {
                label: 'Deployment',
                steps: [
                    { id: 'build', label: 'Build', status: 'done', time: { since, until: timeAfter(75) } },
                    { id: 'check', label: 'Check', description: 'Two suites', status: 'failed', time: { since: timeAfter(75), until: timeAfter(80) }, content: h.p('2 of 310 cases failed') },
                    {
                        id: 'upload',
                        label: 'Upload',
                        status: 'running',
                        steps: [
                            { id: 'assets', label: 'Assets', status: 'done' },
                            { id: 'pages', label: 'Pages', status: 'running' },
                        ],
                    },
                    { id: 'announce', label: 'Announce', status: 'pending' },
                ],
            }),
            Steps(h, {
                label: 'Form',
                axis: 'inline',
                onSelect: (id) => Message.Pressed({ id }),
                steps: [
                    { id: 'name', label: 'Name', status: 'done' },
                    { id: 'plan', label: 'Plan', status: 'running' },
                    { id: 'pay', label: 'Payment', status: 'pending' },
                ],
            }),
            Steps(h, { label: 'Order', current: 2, count: 4 }),
        ),
};

const ViewName = Schema.Literals(Struct.keys(views));

const Region = Html.component({ name: 'FeedbackRegion', props: Schema.Struct({ view: ViewName }), model: Schema.Struct({ pressed: Schema.String }), message: Message, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => ({ pressed: '' }),
    update: { Pressed: ($, { id }) => $.set({ pressed: id }) },
    view: (h, { pressed }) => h.div.children(views[h.props.view](h), h.output.attr('aria-label', 'Pressed').children(pressed)),
});

const Props = Schema.Struct({ view: ViewName, language: Schema.optionalKey(Schema.String) });

const Page = Html.component({ name: 'FeedbackPage', props: Props, model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { view, language = 'en' } = h.props;
        return LocaleProvider(h, { props: { locale: new Intl.Locale(language) }, view: ({ lang, dir }) => h.div.attrs({ lang, dir }).children(Region(h, { props: { view } })) });
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const FeedbackCases = Case.make(Page, { progress: { props: Props.make({ view: 'progress' }) }, steps: { props: Props.make({ view: 'steps' }) }, persian: { props: Props.make({ view: 'steps', language: 'fa' }) } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { FeedbackCases };
