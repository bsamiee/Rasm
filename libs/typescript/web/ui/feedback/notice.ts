import { Schema } from 'effect';
import type { View } from 'effect/ui';
import { ActionButton } from '#/actions/button';
import { decorate, type StyleOptions } from '#/decorate';
import { ListItem } from '#/display/list-item';
import { FeedbackProgress } from '#/feedback/progress';
import { type Localized, LocaleProvider } from '#/localization';

// --- [TYPES] ---------------------------------------------------------------------------

interface Notice<Msg, R = never> extends ListItem<Msg, R> {
    readonly tone?: StyleOptions['tone'];
    readonly details?: { readonly label?: string | undefined; readonly content: View.Input<Msg, R> } | undefined;
    readonly progress?: number | null | undefined;
    readonly actions?: readonly ActionButton<Msg, R>[] | undefined;
    readonly announced?: boolean | undefined;
}

const hasSeverity = Schema.is(Schema.Literals(['success', 'warning', 'danger']));

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatSeverity = ({ tone }: Pick<Notice<never>, 'tone'>, locale: Intl.Locale | undefined): string | undefined => (hasSeverity(tone) ? `${LocaleProvider.text(locale)[tone]}: ` : undefined);

const renderNotice = <Msg, R = never>(h: Localized<Msg>, { label, description, leading, trailing, tone, details, progress, actions = [], announced = true, variant = tone === undefined ? undefined : 'soft', ...styleOptions }: Notice<Msg, R> & StyleOptions) => {
    const liveRole = tone === 'danger' ? 'alert' : 'status';
    const severity = formatSeverity({ tone }, h.reads.locale);
    const icon = [h.span.key('sign').attrs({ class: 'part-Notice-sign', 'data-tone': tone, 'aria-hidden': 'true' }).children(leading), severity === undefined ? undefined : h.span.key('severity').attr('data-visually-hidden', '').children(severity)];
    return decorate(h.div.attrs({ class: 'part-Notice', role: announced ? liveRole : undefined }), 'card', { ...styleOptions, tone, variant }).children(
        ListItem(h, { label, description, trailing, leading: tone === undefined && leading === undefined ? undefined : icon }, h.div.class('part-Notice-message')),
        progress === undefined ? undefined : FeedbackProgress(h, { label, value: progress, labels: 'hidden', tone: tone ?? 'accent' }),
        details === undefined ? undefined : decorate(h.details, 'disclosure').children(h.summary.children(details.label ?? LocaleProvider.text(h.reads.locale).details), h.div.class('part-Notice-details').children(details.content)),
        actions.length === 0 ? undefined : decorate(h.div, 'stack', { axis: 'inline', gap: '2xs' }).children(actions.map((action) => h.span.key(action.id ?? action.label).children(ActionButton(h, { size: 's', ...action })))),
    );
};

const Notice = Object.assign(renderNotice, {
    formatAnnouncement: (notice: Pick<Notice<never>, 'label' | 'tone'>, locale: Intl.Locale | undefined): string => `${formatSeverity(notice, locale) ?? ''}${notice.label}`,
    isTransient: ({ tone, details, progress, actions = [] }: Pick<Notice<never>, 'tone' | 'details' | 'progress'> & { readonly actions?: readonly unknown[] | undefined }): boolean => tone !== 'warning' && tone !== 'danger' && details === undefined && progress === undefined && actions.length === 0,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Notice };
