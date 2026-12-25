import { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { Clock, DateTime, Duration, Record, Schema, Stream } from 'effect';
import { Subscription, UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Button } from 'effect/ui/kit';
import { decorate, type StyleOptions } from '#/decorate';
import { ListItem } from '#/display/list-item';
import { FeedbackProgress } from '#/feedback/progress';
import { type Localized, LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate('en', { pending: 'Not started', running: 'Running', done: 'Done', failed: 'Failed' }, { ar: { pending: 'لم يبدأ', running: 'قيد التنفيذ', done: 'تم', failed: 'فشل' }, fa: { pending: 'شروع نشده', running: 'در حال اجرا', done: 'انجام شد', failed: 'ناموفق' } });

const tones = { pending: undefined, running: 'accent', done: 'success', failed: 'danger' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface Step<Msg, R = never> extends ListItem<Msg, R> {
    readonly id: string;
    readonly status: 'pending' | 'running' | 'done' | 'failed';
    readonly time?: { readonly since: DateTime.DateTime; readonly until?: DateTime.DateTime | undefined } | undefined;
    readonly content?: View.Input<Msg, R>;
    readonly steps?: readonly Step<Msg, R>[] | undefined;
}

interface Run<Msg, R> extends StyleOptions {
    readonly key?: string | undefined;
    readonly label: string;
    readonly steps: readonly Step<Msg, R>[];
    readonly axis?: 'block' | 'inline' | undefined;
    readonly onSelect?: ((id: string) => Msg) | undefined;
}

interface Position extends StyleOptions {
    readonly key?: string | undefined;
    readonly label: string;
    readonly current: number;
    readonly count: number;
}

const ElapsedTime = Html.component({
    name: 'StepsElapsed',
    props: Schema.Struct({ since: Schema.Finite, until: Schema.optionalKey(Schema.Finite) }),
    model: Schema.Struct({ now: Schema.NullOr(Schema.Finite) }),
    message: UiSchema.TaggedEnum({ Ticked: { now: Schema.Finite } }),
    reads: { locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: () => ({ now: null }),
    update: { Ticked: ($, { now }) => $.set({ now }) },
    subscriptions: ({ props: { until } }) => [
        until === undefined &&
            Subscription.make('clock', [], () =>
                Stream.tick('1 second').pipe(
                    Stream.mapEffect(() => Clock.currentTimeMillis),
                    Stream.map((now) => ({ _tag: 'Ticked' as const, now })),
                ),
            ),
    ],
    view: (h, { now }) => {
        const { since, until = now } = h.props;
        const elapsed = until === null ? undefined : Duration.millis(Math.max(0, until - since));
        const format = Format.of(h.reads.locale ?? texts(h.reads.locale).locale);
        const displayedDuration = h.props.until === undefined && elapsed !== undefined ? Duration.seconds(Math.floor(Duration.toSeconds(elapsed))) : elapsed;
        return decorate(h.time.attrs({ part: 'Steps-time', datetime: displayedDuration === undefined ? undefined : `PT${Duration.toSeconds(displayedDuration)}S` }), 'description').children(displayedDuration === undefined ? '' : format.duration(displayedDuration, { style: 'short' }));
    },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const renderSteps = <Msg, R>(h: Localized<Msg>, key: string, steps: readonly Step<Msg, R>[], onSelect: Run<Msg, R>['onSelect']): View.Children<Msg, R> => {
    const text = texts(h.reads.locale);
    return steps.map(({ id, status, time, content, steps: nestedSteps = [], leading, trailing, ...listItem }) => {
        const elapsed = time === undefined ? undefined : ElapsedTime(h, { key: `${key}/${id}`, props: { since: DateTime.toEpochMillis(time.since), ...(time.until !== undefined && { until: DateTime.toEpochMillis(time.until) }) } });
        const mark = [h.span.key('mark').attrs({ part: 'Steps-mark', 'data-status': status, 'data-tone': tones[status], 'aria-hidden': 'true' }).children(leading), h.span.key('status').attr('data-visually-hidden', '').children(`${text[status]}: `)];
        const item = { ...listItem, leading: mark, trailing: trailing === undefined && elapsed === undefined ? undefined : h.span.attr('part', 'Steps-trailing').children(trailing, elapsed) };
        const isFinished = status === 'done' || status === 'failed';
        const isRunning = status === 'running' && !nestedSteps.some((step) => step.status === 'running');
        const body = content === undefined && nestedSteps.length === 0 ? undefined : h.div.attr('part', 'Steps-content').children(content, nestedSteps.length === 0 ? undefined : h.ol.attr('part', 'Steps-list').children(renderSteps(h, `${key}/${id}`, nestedSteps, onSelect)));
        const selectButton = onSelect === undefined || !isFinished ? undefined : Button(h, { element: decorate(h.button, 'button', { variant: 'link', size: 's' }), onPress: onSelect(id) });
        const isDisclosure = body !== undefined && selectButton === undefined;
        const stepRow = ListItem(h, item, (isDisclosure ? h.summary : h.div).attr('part', 'Steps-row'), selectButton);
        return h.li
            .key(id)
            .attrs({ part: 'Steps-step', 'data-status': status, 'aria-current': isRunning ? 'step' : undefined })
            .children(isDisclosure ? h.details.attr('open', status === 'failed' || status === 'running' ? '' : undefined).children(stepRow, body) : [stepRow, body]);
    });
};

const Steps = <Msg, R = never>(h: Localized<Msg>, { label, size, tone, variant, density, scheme, ...options }: Run<Msg, R> | Position) => {
    const styleOptions = { size, tone, variant, density, scheme };
    return 'count' in options
        ? FeedbackProgress(h, { ...styleOptions, key: options.key, label, value: options.current, maximum: options.count, divisions: options.count, text: LocaleProvider.text(h.reads.locale).position({ position: options.current, count: options.count }) })
        : h.div.attrs({ part: 'Steps', 'data-axis': options.axis, ...Record.mapKeys(styleOptions, (name) => `data-${name}`) }).children(h.ol.attrs({ part: 'Steps-list', 'aria-label': label }).children(renderSteps(h, options.key ?? label, options.steps, options.onSelect)));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Steps };
