import { translate } from '@rasm/intl/translate';
import { Record } from 'effect';
import type { View } from 'effect/ui';
import { decorate } from '#/decorate';
import type { Localized } from '#/localization';
import { PanesFrame } from '#/panes/frame';
import { SplitTree } from '#/panes/split-tree';

// --- [OPERATIONS] ----------------------------------------------------------------------

const text = translate('en', { divider: ({ first, second }: { readonly first: string; readonly second: string }) => `Divider between ${first} and ${second}` }, { ar: { divider: ({ first, second }) => `الفاصل بين ${first} و${second}` }, fa: { divider: ({ first, second }) => `جداکنندهٔ ${first} و ${second}` } });

const Frame = decorate(PanesFrame);

const SplitView = <Msg, R = never>(
    h: Localized<Msg>,
    {
        key,
        label,
        axis = 'inline',
        panes,
        current = null,
        onSizes,
    }: {
        readonly key?: string;
        readonly label: string;
        readonly axis?: 'inline' | 'block';
        readonly panes: readonly { readonly id: string; readonly title: string; readonly size?: number; readonly minimum?: number; readonly maximum?: number; readonly collapsible?: boolean; readonly priority?: number; readonly content: () => View.Input<Msg, R> }[];
        readonly current?: string | null;
        readonly onSizes?: (sizes: Readonly<Record<string, number>>) => Msg;
    },
) => {
    const tree = SplitTree.fromSizes(
        panes.map(({ id, size = 1 }) => [id, size]),
        axis,
    );
    const messages = text(h.reads.locale);
    const formatTitles = (ids: readonly string[]) =>
        panes
            .filter(({ id }) => ids.includes(id))
            .map(({ title }) => title)
            .join(', ');
    return Frame<Msg, R>(h, {
        ...(key !== undefined && { key }),
        props: { tree, active: current, limits: Record.fromIterableWith(panes, ({ id, minimum, maximum, collapsible, priority }) => [id, Record.filter({ minimum, maximum, collapsible, priority }, (value) => value !== undefined)]), isUncontrolled: onSizes === undefined },
        onEmit: { Resized: ({ changes }) => onSizes?.(tree.resize(changes).sizes), Equalized: ({ divider }) => onSizes?.(tree.equalize(divider).sizes), Activated: () => undefined },
        view: (frame) =>
            frame.root(h.div.attrs({ role: 'group', 'aria-label': label })).children(
                panes.map(({ id, title, content }) => frame.pane(h.section.key(id).attr('aria-label', title), id).attr('tabindex', '0').children(content())),
                frame.dividers.map((divider) => frame.divider(h.div.key(`divider ${divider.divider}`).attr('aria-label', messages.divider({ first: formatTitles(divider.panes.first), second: formatTitles(divider.panes.second) })), divider)),
            ),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { SplitView };
