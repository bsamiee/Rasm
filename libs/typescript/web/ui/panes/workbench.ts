import { translate } from '@rasm/intl/translate';
import type { UndoHistory } from '@rasm/web-interaction/undo-history';
import { Array, Equal, Option, Record, Struct } from 'effect';
import type { View } from 'effect/ui';
import { Tabs } from 'effect/ui/kit';
import { decorate } from '#/decorate';
import type { Localized } from '#/localization';
import { PanesFrame } from '#/panes/frame';
import type { WorkbenchLayout } from '#/panes/workbench-layout';

// --- [TYPES] ---------------------------------------------------------------------------

type Commit = NonNullable<Parameters<typeof UndoHistory.commit>[2]>;

interface Options<Msg, R> {
    readonly layout: WorkbenchLayout;
    readonly onLayout: (layout: WorkbenchLayout, commit?: Commit) => Msg;
    readonly tab: (document: string, id: string) => { readonly title: string; readonly icon?: View.Input<Msg>; readonly dirty?: boolean; readonly busy?: boolean; readonly content: () => View.Input<Msg, R> };
    readonly onClose: (id: string) => Msg;
    readonly panes?: Readonly<Record<string, { readonly title: string; readonly minimum?: number; readonly maximum?: number; readonly collapsible?: boolean; readonly priority?: number; readonly content: () => View.Input<Msg, R> }>>;
    readonly canDrop?: (pane: string, side: (typeof sides)[number]) => boolean;
    readonly defaultLayout?: WorkbenchLayout;
}

// --- [VALUES] --------------------------------------------------------------------------

const sides = ['start', 'end', 'top', 'bottom'] as const;

const text = translate(
    'en',
    {
        workbench: 'Workbench',
        tabs: 'Open tabs',
        unsaved: 'Unsaved changes',
        pinned: 'Pinned',
        closeNamed: ({ name }: { readonly name: string }) => `Close ${name}`,
        divider: ({ first, second }: { readonly first: string; readonly second: string }) => `Divider between ${first} and ${second}`,
        show: ({ name }: { readonly name: string }) => `Show ${name}`,
        hide: ({ name }: { readonly name: string }) => `Hide ${name}`,
        close: 'Close tab',
        reopen: 'Reopen closed tab',
        pin: 'Pin tab',
        unpin: 'Unpin tab',
        previousTab: 'Previous tab',
        nextTab: 'Next tab',
        back: 'Back',
        forward: 'Forward',
        previous: 'Previous pane',
        next: 'Next pane',
        zoom: 'Enlarge pane',
        restore: 'Restore panes',
        equalize: 'Make panes equal',
        reset: 'Reset layout',
        'focus start': 'Go to the pane before',
        'focus end': 'Go to the pane after',
        'focus top': 'Go to the pane above',
        'focus bottom': 'Go to the pane below',
        'split start': 'Move tab to a new pane before',
        'split end': 'Move tab to a new pane after',
        'split top': 'Move tab to a new pane above',
        'split bottom': 'Move tab to a new pane below',
        'grow start': 'Widen pane toward the start',
        'grow end': 'Widen pane toward the end',
        'grow top': 'Heighten pane upward',
        'grow bottom': 'Heighten pane downward',
    },
    {
        ar: {
            workbench: 'مساحة العمل',
            tabs: 'علامات التبويب المفتوحة',
            unsaved: 'تغييرات غير محفوظة',
            pinned: 'مثبتة',
            closeNamed: ({ name }) => `إغلاق ${name}`,
            divider: ({ first, second }) => `الفاصل بين ${first} و${second}`,
            show: ({ name }) => `إظهار ${name}`,
            hide: ({ name }) => `إخفاء ${name}`,
            close: 'إغلاق علامة التبويب',
            reopen: 'إعادة فتح علامة التبويب المغلقة',
            pin: 'تثبيت علامة التبويب',
            unpin: 'إلغاء تثبيت علامة التبويب',
            previousTab: 'علامة التبويب السابقة',
            nextTab: 'علامة التبويب التالية',
            back: 'رجوع',
            forward: 'تقدم',
            previous: 'الجزء السابق',
            next: 'الجزء التالي',
            zoom: 'تكبير الجزء',
            restore: 'استعادة الأجزاء',
            equalize: 'مساواة الأجزاء',
            reset: 'إعادة ضبط التخطيط',
            'focus start': 'الانتقال إلى الجزء الذي قبله',
            'focus end': 'الانتقال إلى الجزء الذي بعده',
            'focus top': 'الانتقال إلى الجزء الأعلى',
            'focus bottom': 'الانتقال إلى الجزء الأسفل',
            'split start': 'نقل علامة التبويب إلى جزء جديد قبله',
            'split end': 'نقل علامة التبويب إلى جزء جديد بعده',
            'split top': 'نقل علامة التبويب إلى جزء جديد فوقه',
            'split bottom': 'نقل علامة التبويب إلى جزء جديد تحته',
            'grow start': 'توسيع الجزء نحو البداية',
            'grow end': 'توسيع الجزء نحو النهاية',
            'grow top': 'توسيع الجزء إلى الأعلى',
            'grow bottom': 'توسيع الجزء إلى الأسفل',
        },
        fa: {
            workbench: 'میز کار',
            tabs: 'زبانه‌های باز',
            unsaved: 'تغییرات ذخیره‌نشده',
            pinned: 'سنجاق‌شده',
            closeNamed: ({ name }) => `بستن ${name}`,
            divider: ({ first, second }) => `جداکنندهٔ ${first} و ${second}`,
            show: ({ name }) => `نمایش ${name}`,
            hide: ({ name }) => `پنهان کردن ${name}`,
            close: 'بستن زبانه',
            reopen: 'باز کردن دوبارهٔ زبانهٔ بسته‌شده',
            pin: 'سنجاق کردن زبانه',
            unpin: 'برداشتن سنجاق زبانه',
            previousTab: 'زبانهٔ قبلی',
            nextTab: 'زبانهٔ بعدی',
            back: 'عقب',
            forward: 'جلو',
            previous: 'بخش قبلی',
            next: 'بخش بعدی',
            zoom: 'بزرگ کردن بخش',
            restore: 'بازگرداندن بخش‌ها',
            equalize: 'یکسان کردن بخش‌ها',
            reset: 'بازنشانی چیدمان',
            'focus start': 'رفتن به بخش پیشین',
            'focus end': 'رفتن به بخش پسین',
            'focus top': 'رفتن به بخش بالا',
            'focus bottom': 'رفتن به بخش پایین',
            'split start': 'بردن زبانه به بخشی تازه در پیش',
            'split end': 'بردن زبانه به بخشی تازه در پس',
            'split top': 'بردن زبانه به بخشی تازه در بالا',
            'split bottom': 'بردن زبانه به بخشی تازه در پایین',
            'grow start': 'گسترش بخش به سوی آغاز',
            'grow end': 'گسترش بخش به سوی پایان',
            'grow top': 'گسترش بخش به بالا',
            'grow bottom': 'گسترش بخش به پایین',
        },
    },
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const Frame = decorate(PanesFrame);

const TabStrip = decorate(Tabs);

const listActions = <Msg, R>(h: Localized<Msg>, { layout, onLayout, tab, onClose, panes = {}, canDrop = () => true, defaultLayout }: Options<Msg, R>) => {
    const messages = text(h.reads.locale);
    const { tree, active, groups } = layout;
    const arrangement = tree.zoom(null).arrange({ width: 1, height: 1 });
    const group = active === null ? undefined : groups[active];
    const selected = layout.selected();
    const createAction = (id: string, label: string, message: Msg | undefined) => ({ id, label, group: messages.workbench, disabled: message === undefined, ...(message !== undefined && { message }) });
    const commit = (next: WorkbenchLayout | undefined) => (next === undefined || Equal.equals(next, layout) ? undefined : onLayout(next, {}));
    const replace = (next: WorkbenchLayout | undefined) => (next === undefined || Equal.equals(next, layout) ? undefined : onLayout(next));
    const activate = (pane: string | undefined) => replace(pane === undefined ? undefined : layout.activate(pane));
    const selectAdjacent = (offset: 1 | -1) => {
        const ids = group?.tabs.map(Struct.get('id')) ?? [];
        const index = selected === undefined ? -1 : ids.indexOf(selected.id);
        const next = index === -1 ? undefined : ids[(index + offset + ids.length) % ids.length];
        return replace(next === undefined ? undefined : layout.selectTab(next));
    };
    const grow = (side: (typeof sides)[number]) => commit(active === null ? undefined : layout.resize(arrangement.resizeToward(active, side, 0.05).map(({ extent: _, ...change }) => change)));
    const splitTab = (side: (typeof sides)[number]) => (active === null || selected === undefined || (group?.tabs.length ?? 0) < 2 || !canDrop(active, side) ? undefined : onLayout(layout.moveTab(selected.id, { beside: active, side }), {}));
    const isPinned = selected?.kind === 'pinned';
    const closeMessage = selected === undefined || isPinned || tab(selected.document, selected.id).busy === true ? undefined : onClose(selected.id);
    const forEachSide = (name: 'focus' | 'split' | 'grow', message: (side: (typeof sides)[number]) => Msg | undefined) => sides.map((side) => createAction(`${name} ${side}`, messages[`${name} ${side}`], message(side)));
    const paneActions = Record.toEntries(panes).map(([pane, { title }]) => {
        const isVisible = tree.zoom(null).visible.includes(pane);
        const hide = () => Option.getOrElse(tree.collapse(pane), () => layout.removePane(pane).tree);
        const show = () => (tree.panes.includes(pane) ? layout.reveal(pane) : layout.splitPane(pane, { beside: tree.panes[0] ?? pane, side: 'start' }));
        return createAction(`pane ${pane}`, isVisible ? messages.hide({ name: title }) : messages.show({ name: title }), commit(isVisible ? layout.withTree(hide()) : show()));
    });
    return [
        createAction('close', messages.close, closeMessage),
        createAction('reopen', messages.reopen, commit(layout.closedTabs.length === 0 ? undefined : layout.reopenTab())),
        createAction('pin', isPinned ? messages.unpin : messages.pin, replace(selected === undefined ? undefined : layout.setTabKind(selected.id, isPinned ? 'regular' : 'pinned'))),
        createAction('previousTab', messages.previousTab, selectAdjacent(-1)),
        createAction('nextTab', messages.nextTab, selectAdjacent(1)),
        createAction('back', messages.back, replace(layout.navigate(-1))),
        createAction('forward', messages.forward, replace(layout.navigate(1))),
        ...forEachSide('split', splitTab),
        createAction('previous', messages.previous, activate(tree.adjacent(active, -1))),
        createAction('next', messages.next, activate(tree.adjacent(active, 1))),
        ...forEachSide('focus', (side) => activate(active === null ? undefined : Option.getOrUndefined(arrangement.neighbor(active, side)))),
        ...forEachSide('grow', grow),
        createAction('zoom', tree.zoomed === null ? messages.zoom : messages.restore, commit(tree.panes.length < 2 ? undefined : layout.zoom(tree.zoomed === null ? active : null))),
        createAction('equalize', messages.equalize, commit(layout.equalize())),
        ...(defaultLayout === undefined ? [] : [createAction('reset', messages.reset, commit(layout.withTree(defaultLayout.tree)))]),
        ...paneActions,
    ];
};

const Workbench = Object.assign(
    <Msg, R = never>(h: Localized<Msg>, options: Options<Msg, R> & { readonly key?: string; readonly label?: string; readonly mounted?: number; readonly empty?: View.Input<Msg, R> }) => {
        const { key, label, layout, onLayout, tab, onClose, panes = {}, mounted = 6, empty } = options;
        const messages = text(h.reads.locale);
        const { tree, active, groups } = layout;
        const mountedTabs = layout.recentTabs(mounted);
        const titleOf = (pane: string) => {
            const selected = layout.selected(pane);
            return panes[pane]?.title ?? (selected === undefined ? messages.tabs : tab(selected.document, selected.id).title);
        };
        const report = (next: WorkbenchLayout, commitOptions?: Commit) => (Equal.equals(next, layout) ? undefined : onLayout(next, commitOptions));
        const renderTabs = (pane: string) => {
            const { tabs } = groups[pane] ?? { tabs: [] };
            const selected = layout.selected(pane)?.id ?? null;
            const items = tabs.map(({ id, document, kind }) => ({ id, kind, ...tab(document, id) }));
            return TabStrip(h, {
                key: `tabs ${pane}`,
                props: { value: selected, tabs: tabs.map(({ id }) => ({ value: id, keepMounted: mountedTabs.has(id) })), activateOnFocus: true },
                onEmit: { Selected: ({ value }) => report(layout.selectTab(value)) },
                view: (parts) =>
                    parts.root(h.div).children(
                        parts.list(h.div.attr('aria-label', messages.tabs)).children(
                            items.map(({ id, kind, title, icon, dirty = false, busy = false }) => {
                                const isPinned = kind === 'pinned';
                                return h.div
                                    .key(id)
                                    .attrs({ part: 'Workbench-tab', role: 'presentation', 'data-selected': id === selected ? '' : undefined, 'data-kind': kind })
                                    .children(
                                        parts
                                            .tab({ element: h.button.attrs({ type: 'button', 'aria-keyshortcuts': isPinned ? undefined : 'Delete', 'aria-busy': busy ? 'true' : undefined }), value: id })
                                            .on('keydown', ({ key: pressedKey }) => (pressedKey === 'Delete' && !isPinned && !busy ? onClose(id) : undefined), { preventDefault: true })
                                            .children(
                                                icon,
                                                h.span.attr('part', 'Workbench-title').children(title),
                                                dirty ? h.span.attrs({ part: 'Workbench-unsaved', role: 'img', 'aria-label': messages.unsaved }) : null,
                                                isPinned ? h.span.attrs({ part: 'Workbench-pinned', role: 'img', 'aria-label': messages.pinned }) : null,
                                            ),
                                        isPinned
                                            ? null
                                            : decorate(h.button, 'button', { shape: 'square', size: 'xs', variant: 'ghost' })
                                                  .attrs({ type: 'button', tabindex: '-1', 'aria-hidden': 'true', title: messages.closeNamed({ name: title }) })
                                                  .disabled(busy)
                                                  .on('click', onClose(id))
                                                  .children(h.svg.attrs({ viewBox: '0 0 12 12', 'aria-hidden': 'true' }).children(h.path.attr('d', 'M3 3l6 6M9 3l-6 6'))),
                                    );
                            }),
                        ),
                        h.div.attr('part', 'Workbench-body').children(
                            items.map(({ id, content }) => parts.panel({ element: h.div, value: id })?.children(content())),
                            tabs.length === 0 ? h.div.attr('part', 'Workbench-empty').children(empty) : null,
                        ),
                    ),
            });
        };
        return Frame<Msg, R>(h, {
            ...(key !== undefined && { key }),
            props: { tree, active, selectedTab: layout.selected()?.id ?? null, limits: Record.map(panes, ({ minimum, maximum, collapsible, priority }) => Record.filter({ minimum, maximum, collapsible, priority }, (value) => value !== undefined)) },
            onEmit: { Resized: ({ changes, divider, time }) => report(layout.resize(changes), { step: { kind: `resize ${divider}`, at: time } }), Equalized: ({ divider }) => report(layout.equalize(divider), {}), Activated: ({ pane }) => report(layout.activate(pane)) },
            view: (frame) =>
                frame.root(h.div.attrs({ role: 'group', 'aria-label': label ?? messages.workbench })).children(
                    tree.panes.map((pane) => frame.pane(h.section.key(pane).attr('aria-label', titleOf(pane)), pane).children(pane in groups ? renderTabs(pane) : h.div.attr('part', 'Workbench-body').children(panes[pane]?.content()))),
                    tree.panes.length === 0 ? h.div.attr('part', 'Workbench-empty').children(empty) : null,
                    frame.dividers.map((divider) => {
                        const titlesOf = (ids: readonly string[]) => Array.map(ids, titleOf).join(', ');
                        return frame.divider(h.div.key(`divider ${divider.divider}`).attr('aria-label', messages.divider({ first: titlesOf(divider.panes.first), second: titlesOf(divider.panes.second) })), divider);
                    }),
                ),
        });
    },
    { actions: listActions },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Workbench };
