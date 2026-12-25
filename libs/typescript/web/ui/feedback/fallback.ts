import { translate } from '@rasm/intl/translate';
import { Option } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import type { View } from 'effect/ui';
import { ActionButton } from '#/actions/button';
import { decorate } from '#/decorate';
import { ListItem } from '#/display/list-item';
import { Notice } from '#/feedback/notice';
import type { Localized } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate(
    'en',
    { loading: ({ label }: { readonly label: string }) => `Loading ${label}`, failed: ({ label }: { readonly label: string }) => `${label} could not be loaded` },
    { ar: { loading: ({ label }) => `جارٍ تحميل ${label}`, failed: ({ label }) => `تعذّر تحميل ${label}` }, fa: { loading: ({ label }) => `در حال بارگذاری ${label}`, failed: ({ label }) => `بارگذاری ${label} ناموفق بود` } },
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const Fallback = <Msg, A, E, R = never>(
    h: Localized<Msg>,
    result: AsyncResult.AsyncResult<A, E>,
    {
        label,
        sample,
        failure,
        empty,
        children,
    }: {
        readonly label: string;
        readonly sample?: NoInfer<A> | undefined;
        readonly failure: (error: E) => Notice<Msg, R>;
        readonly empty?: (ListItem<Msg, R> & { readonly when: (value: NoInfer<A>) => boolean; readonly actions?: readonly ActionButton<Msg, R>[] | undefined }) | undefined;
        readonly children: (value: A) => View.Input<Msg, R>;
    },
) => {
    const text = texts(h.reads.locale);
    const isFailed = AsyncResult.isFailure(result) && !result.waiting;
    const toFailureNotice = (): Notice<Msg, R> => Option.match(AsyncResult.error(result), { onNone: () => ({ label: text.failed({ label }) }), onSome: failure });
    const renderEmpty = ({ when: _, actions = [], ...item }: NonNullable<typeof empty>) =>
        decorate(h.div.class('part-Fallback-empty'), 'stack', { align: 'center', gap: 's' }).children(
            ListItem(h, item, h.div.class('part-Fallback-message')),
            actions.length === 0 ? undefined : decorate(h.div, 'stack', { axis: 'inline', justify: 'center', gap: '2xs' }).children(actions.map((action) => h.span.key(action.id ?? action.label).children(ActionButton(h, action)))),
        );
    return h.div.attrs({ class: 'part-Fallback', 'aria-busy': result.waiting || AsyncResult.isInitial(result) ? 'true' : undefined }).children(
        Option.match(AsyncResult.value(result), {
            onNone: () =>
                isFailed
                    ? h.div.key('failure').children(Notice(h, { tone: 'danger', ...toFailureNotice() }))
                    : h.div
                          .key('loading')
                          .class('part-Fallback-loading')
                          .children(
                              h.span.attrs({ role: 'status', 'data-visually-hidden': '' }).children(text.loading({ label })),
                              sample === undefined ? decorate(h.div.attrs({ 'aria-hidden': 'true', 'data-breathe': '' }), 'skeleton') : h.div.attrs({ class: 'part-Fallback-sample', 'aria-hidden': 'true', 'data-breathe': '', inert: '' }).children(children(sample)),
                          ),
            onSome: (value) =>
                h.div
                    .key('content')
                    .class('part-Fallback-content')
                    .children(isFailed ? h.div.key('stale').children(Notice(h, { ...toFailureNotice(), tone: 'warning' })) : undefined, h.div.key('value').children(empty?.when(value) === true ? renderEmpty(empty) : children(value))),
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Fallback };
