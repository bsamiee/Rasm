import type { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { SearchMatcher } from '@rasm/search/matcher';
import { KeyScope } from '@rasm/web-interaction/keyboard/scope';
import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { Hover } from '@rasm/web-interaction/pointer/hover';
import { LayoutTransition } from '@rasm/web-motion/layout-transition';
import { type AppHotkeyBinding, formatForAria, getHotkeyManager, isHotkeySequence, parseHotkey, resolveHotkeys } from '@tanstack/hotkeys';
import { Array, Effect, Function, Match, MutableRef, Number, Option, Predicate, Queue, Record, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Command, Component, Mount, UiSchema, View } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { Dialog, ListNavigation } from 'effect/ui/kit';
import { CommandRegistry } from '#/commands/registry';
import { DisplayShortcut } from '#/display/shortcut';
import { Localized } from '#/localized';
import { Part } from '#/part';

// --- [VALUES] --------------------------------------------------------------------------

const DEFAULT_KEYS = {
    next: ['ArrowDown', 'Control+N'],
    previous: ['ArrowUp', 'Control+P'],
    nextGroup: ['Alt+ArrowDown'],
    previousGroup: ['Alt+ArrowUp'],
    first: ['Mod+ArrowUp', 'Home'],
    last: ['Mod+ArrowDown', 'End'],
    select: ['Enter'],
    back: ['Backspace'],
    escape: ['Escape'],
    actions: ['Mod+K'],
} as const satisfies Record.ReadonlyRecord<string, readonly AppHotkeyBinding[]>;

const OPTION_ATTRIBUTE = 'data-command-option';

const EMPTY_PAGE = { id: '', kind: 'list', query: '', highlightedId: null, values: {}, error: null } as const;

const FieldRef = Html.ref('CommandField', 'input');
const OptionRef = Html.ref('CommandOption', 'div');

// --- [TYPES] ---------------------------------------------------------------------------

type RegistryValue = Component.Shared.Value<typeof CommandRegistry>;
type OfferedCommand = RegistryValue['offers'][number]['commands'][number];

interface Section {
    readonly title: string | undefined;
    readonly commands: readonly OfferedCommand[];
}

const FormValues = Schema.Record(Schema.String, Schema.String);
const KeyAction = Schema.Literals(Record.keys(DEFAULT_KEYS));
const KeyBinding = Schema.Struct({ hotkey: Shortcuts.Binding, action: Schema.optionalKey(KeyAction) });
const Page = Schema.Struct({ id: Schema.String, kind: Schema.Literals(['list', 'actions', 'form']), query: Schema.String, highlightedId: Schema.NullOr(Schema.String), values: FormValues, error: Schema.NullOr(Schema.String) });
const Placement = Schema.Literals(['dialog', 'inline']);
const ReachableOffers = Schema.Array(Schema.Struct({ offerId: Schema.String, isScoped: Schema.Boolean }));

const Message = UiSchema.TaggedEnum({
    RequestedOpen: { offers: ReachableOffers, commandId: Schema.NullOr(Schema.String) },
    ChangedOffers: { offers: ReachableOffers },
    RequestedClose: {},
    FinishedClosing: {},
    ChangedQuery: { query: Schema.String },
    PressedKey: { action: KeyAction, isRepeat: Schema.Boolean },
    HighlightedOption: { id: Schema.String },
    SelectedOption: { id: Schema.String },
    ClickedBreadcrumb: { depth: Schema.Int },
    PaintedClosed: { request: CommandRegistry.Message },
});

const OpenEvent = UiSchema.TaggedEnum({ ChangedOpen: { open: Schema.Boolean } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const getTexts = translate(
    'en',
    {
        commands: 'Commands',
        recent: 'Recent',
        loading: 'Loading',
        loadFailed: 'Could not load results',
        backTo: ({ page }: { readonly page: string }) => `Back to ${page}`,
        noResultsFor: (query: string) => `No results for “${query}”`,
        useQueryWith: (query: string) => `Use “${query}” with`,
        moreResults: (count: number, format: Format) => `${format.number(count)} more. Keep typing to narrow the list`,
    },
    {
        ar: {
            commands: 'الأوامر',
            recent: 'الأخيرة',
            loading: 'جارٍ التحميل',
            loadFailed: 'تعذّر تحميل النتائج',
            backTo: ({ page }) => `العودة إلى ${page}`,
            noResultsFor: (query) => `لا توجد نتائج لـ «${query}»`,
            useQueryWith: (query) => `استخدام «${query}» مع`,
            moreResults: (count, format) => `${format.number(count)} أخرى. تابع الكتابة لتضييق القائمة`,
        },
        fa: {
            commands: 'فرمان‌ها',
            recent: 'اخیر',
            loading: 'در حال بارگیری',
            loadFailed: 'بارگیری نتیجه‌ها ناموفق بود',
            backTo: ({ page }) => `بازگشت به ${page}`,
            noResultsFor: (query) => `نتیجه‌ای برای «${query}» یافت نشد`,
            useQueryWith: (query) => `استفاده از «${query}» با`,
            moreResults: (count, format) => `${format.number(count)} مورد دیگر. برای محدود کردن فهرست به نوشتن ادامه دهید`,
        },
    },
);

const focusField = HtmlCommand.Focus.make({ ref: FieldRef }).pipe(Command.asNoop);
const selectField = HtmlCommand.Select.make({ ref: FieldRef }).pipe(Command.asNoop);
const revealOption = (id: string) => HtmlCommand.ScrollIntoView.make({ ref: OptionRef.at(id), options: { block: 'nearest' } }).pipe(Command.asNoop);

const rootPage = ({ root = '', query = '' }: { readonly root?: string | undefined; readonly query?: string | undefined }): typeof Page.Type => ({ ...EMPTY_PAGE, id: root, query });
const takeField = ({ query }: typeof Page.Type, root: typeof Page.Type) => [focusField, ...(query !== '' && query === root.query ? [selectField] : [])];

const firstChords = (hotkey: AppHotkeyBinding) => resolveHotkeys(hotkey).flatMap((resolved) => (isHotkeySequence(resolved) ? parseHotkey(resolved).slice(0, 1) : parseHotkey(resolved)));

const commandAttrs = ({ tone, disabled, busy, shortcut }: OfferedCommand): Html.Attributes => ({ 'data-tone': tone, 'aria-disabled': disabled ? 'true' : undefined, 'aria-busy': busy ? 'true' : undefined, 'aria-keyshortcuts': shortcut === undefined ? undefined : (formatForAria(shortcut) ?? undefined) });

const shortcutsOf = ({ id, quick, shortcut }: OfferedCommand) => Array.fromNullishOr(shortcut).map((hotkey) => ({ id, quick, hotkey }));

// --- [LISTING]

const isTypedText = (hotkey: AppHotkeyBinding): boolean => !firstChords(hotkey).some(({ ctrl, meta, alt, key = '' }) => ctrl || meta || alt || key.length > 1);

const rankWith = Function.memoize((matcher: SearchMatcher) =>
    matcher.rank({
        fields: {
            label: { value: ({ label }: OfferedCommand) => label, weight: 3, omissions: true },
            keywords: { value: ({ keywords = [] }: OfferedCommand) => keywords, weight: 2, omissions: true },
            parentLabel: { value: ({ parentLabel = '' }: OfferedCommand) => parentLabel },
            group: { value: ({ group = '' }: OfferedCommand) => group },
            description: { value: ({ description = '' }: OfferedCommand) => description, initials: false },
        },
    }),
);

const buildIndex = Function.memoize(({ offers, recentIds }: RegistryValue) =>
    Function.memoize((reachableOffers: typeof ReachableOffers.Type) => {
        const offersById = new Map(offers.map((offer) => [offer.id, offer] as const));
        const lists = reachableOffers.flatMap(({ offerId, isScoped }) => Array.fromNullishOr(offersById.get(offerId)).map(({ commands }) => ({ commands, isScoped })));
        const offered = lists.flatMap(({ commands }) => commands);
        const commandsById = new Map(offered.toReversed().map((command) => [command.id, command] as const));
        const commands = offered.filter((command) => commandsById.get(command.id) === command);
        const recentCommands = recentIds.flatMap((id) => Array.fromNullishOr(commandsById.get(id)));
        const searchableCommands = [...new Set([...recentCommands, ...commands])].filter(({ isQueryResult }) => !isQueryResult);
        const sources = commands.filter(({ handlesQuery }) => handlesQuery);
        const isRow = ({ rowId }: OfferedCommand) => rowId === undefined;
        const groupByPage = (members: readonly OfferedCommand[]) => Map.groupBy(members, ({ parentId }) => parentId).set('', members.filter(isRow));
        const collectIds = (members: readonly OfferedCommand[]) => new Set([...members.map(({ id }) => id), ...(members.some(isRow) ? [''] : [])]);
        const isEnabled = (command: OfferedCommand) => CommandRegistry.isEnabled(command, commandsById.get(command.rowId ?? ''));
        const findRunnable = (command: OfferedCommand): OfferedCommand | undefined => (command.defaultActionId === undefined ? [command].find(isEnabled) : UndefinedOr.map(commandsById.get(command.defaultActionId), findRunnable));
        return {
            commandsById,
            isEnabled,
            findRunnable,
            recentCommands,
            scopedCommands: new Set(lists.flatMap((list) => (list.isScoped ? list.commands : []))),
            formCommands: commands.filter((command) => isRow(command) && command.form !== undefined),
            hotkeys: Array.dedupeWith(
                commands.flatMap(({ shortcut }) => (shortcut === undefined ? [] : resolveHotkeys(shortcut).filter((hotkey) => !isTypedText(hotkey)))),
                Shortcuts.overlaps,
            ),
            childrenById: Map.groupBy(commands, ({ parentId }) => parentId),
            searchableById: groupByPage(searchableCommands),
            queryResultsById: groupByPage(commands.filter(({ isQueryResult }) => isQueryResult)),
            loadingIds: collectIds(sources.filter(({ busy }) => busy)),
            failedIds: collectIds(sources.filter(({ busy, hasFailed }) => hasFailed && !busy)),
        };
    }),
);

const groupCommands = (commands: readonly OfferedCommand[]): readonly Section[] => [...Map.groupBy(commands, ({ group }) => group)].map(([title, members]) => ({ title, commands: members }));

const buildListing = (registry: RegistryValue, reachableOffers: typeof ReachableOffers.Type, { id, kind, query, highlightedId, values }: typeof Page.Type, { recentLimit, limit, matcher }: { readonly recentLimit: number; readonly limit: number; readonly matcher: SearchMatcher }, texts: ReturnType<typeof getTexts>) => {
    const index = buildIndex(registry)(reachableOffers);
    const text = query.trim();
    const isSearching = kind !== 'form' && String.isNonEmpty(text);
    const pageCommand = index.commandsById.get(id);
    const matches = isSearching ? rankWith(matcher)(index.searchableById.get(id) ?? [], text) : [];
    const visibleMatches = matches.slice(0, limit);
    const rangesByCommand = new Map(visibleMatches.map(({ item, ranges }) => [item, ranges] as const));
    const results = [...visibleMatches.map(({ item }) => item), ...(isSearching ? (index.queryResultsById.get(id) ?? []) : [])];
    const acceptsText = ({ form }: OfferedCommand) => form?.fields.slice(0, 1).every(({ name }) => Option.isNone(form.validate(name, text))) === true;
    const fallbackCommands = isSearching && kind === 'list' ? index.formCommands.filter((command) => !results.includes(command) && acceptsText(command)) : [];
    const defaultSections = () => {
        const pageCommands = kind === 'form' ? [] : (index.childrenById.get(id) ?? []);
        const recent = new Set(id === '' ? index.recentCommands.filter((command) => !index.scopedCommands.has(command)).slice(0, recentLimit) : []);
        const groups = Map.groupBy(pageCommands, (command) => index.scopedCommands.has(command));
        return [...groupCommands(groups.get(true) ?? []), { title: texts.recent, commands: [...recent] }, ...groupCommands((groups.get(false) ?? []).filter((command) => !recent.has(command)))];
    };
    const sections = isSearching ? [...groupCommands(results.slice(0, limit)), { title: texts.useQueryWith(text), commands: fallbackCommands }] : defaultSections();
    const visibleSections = Array.mapAccum(sections, limit, (remaining, { title, commands: members }): readonly [number, Section] => [Math.max(0, remaining - members.length), { title, commands: members.slice(0, remaining) }])[1].filter((section) => section.commands.length > 0);
    const commands = visibleSections.flatMap((section) => section.commands);
    const resultCount = isSearching ? matches.length + results.length - visibleMatches.length : Number.sumAll(sections.map((section) => section.commands.length));
    const hasNoMatch = isSearching && resultCount === 0;
    const candidates = hasNoMatch ? commands : commands.filter((command) => !fallbackCommands.includes(command));
    const asksSources = id !== '' || isSearching;
    const chosenCommand = isSearching || pageCommand === undefined ? undefined : candidates.find((command) => command.isChoice && command.checked === true && index.isEnabled(command));
    const highlightedCommand = commands.find((command) => command.id === highlightedId) ?? chosenCommand ?? candidates.find(index.isEnabled) ?? candidates[0];
    const isLoading = asksSources && index.loadingIds.has(id);
    return {
        commandsById: index.commandsById,
        findRunnable: index.findRunnable,
        hotkeys: index.hotkeys,
        highlightedCommand,
        runnableCommand: highlightedCommand && index.findRunnable(highlightedCommand),
        actions: kind !== 'list' || highlightedCommand === undefined || highlightedCommand.isMenu ? [] : (index.childrenById.get(highlightedCommand.id) ?? []),
        pageCommand,
        field: kind === 'form' ? CommandRegistry.nextField(pageCommand?.form, values) : undefined,
        sections: visibleSections,
        commands,
        resultCount,
        hiddenCount: Math.max(0, resultCount - limit),
        hasNoMatch,
        isLoading,
        isLoadingFirstResults: isLoading && commands.length === 0,
        hasFailed: asksSources && index.failedIds.has(id),
        isFallback: (command: OfferedCommand) => fallbackCommands.includes(command),
        getMatchRanges: (command: OfferedCommand) => rangesByCommand.get(command)?.('label') ?? [],
    };
};

// --- [KEYS]

const REPEATING_ACTIONS: ReadonlySet<typeof KeyAction.Type> = new Set(['next', 'previous', 'nextGroup', 'previousGroup']);

const FieldShortcuts = Mount.makeStream(
    'CommandFieldShortcuts',
    { args: { bindings: Schema.Array(KeyBinding), enabledHotkeys: Schema.Array(Schema.Struct({ id: Schema.String, hotkey: Shortcuts.Binding, quick: Schema.Boolean })), ...Struct.Record(['isNested', 'isOpen', 'clearOnEscape'], Schema.Boolean), scope: Schema.String } },
    (node: HTMLInputElement, args, changes) => {
        const latest = MutableRef.make(args);
        const getBinding = (id: string) => {
            const { bindings, enabledHotkeys } = MutableRef.get(latest);
            return UndefinedOr.map(bindings[globalThis.Number(id)], ({ action, hotkey }) =>
                action === undefined
                    ? UndefinedOr.map(
                          enabledHotkeys.find((enabled) => Shortcuts.overlaps(enabled.hotkey, hotkey)),
                          (command) => ({ command, hotkey }),
                      )
                    : { action, hotkey },
            );
        };
        const getKeys = ({ bindings, scope }: typeof args) => Record.fromEntries(bindings.map(({ hotkey, action }, index) => [`${index}`, { hotkey, scope, options: { conflictBehavior: 'allow' as const, ...(action !== undefined && { requireReset: !REPEATING_ACTIONS.has(action) }) } }]));
        const accepts = (id: string) => {
            const { isNested, isOpen, clearOnEscape } = MutableRef.get(latest);
            const isEmpty = node.value === '';
            return UndefinedOr.match(getBinding(id), {
                onUndefined: Function.constFalse,
                onDefined: (binding) => {
                    const leavesCaret = isEmpty || firstChords(binding.hotkey).some(({ ctrl, meta }) => ctrl || meta);
                    const conditions: Partial<Record.ReadonlyRecord<typeof KeyAction.Type, boolean>> = { first: leavesCaret, last: leavesCaret, back: isEmpty && isNested, escape: isNested || (clearOnEscape && !isEmpty) };
                    return 'action' in binding ? isOpen && (conditions[binding.action] ?? true) : binding.command.quick || isEmpty || !Shortcuts.editsText(binding.hotkey);
                },
            });
        };
        const keyChanges = changes.pipe(
            Stream.map((next) => getKeys(MutableRef.setAndGet(latest, next))),
            Stream.changes,
        );
        return Shortcuts.stream(getKeys(args), { target: node, accepts }, keyChanges).pipe(
            Stream.map(({ id, repeat }) => UndefinedOr.map(getBinding(id), (binding) => ('action' in binding ? Message.PressedKey({ action: binding.action, isRepeat: repeat }) : Message.SelectedOption({ id: binding.command.id })))),
            Stream.filter(Predicate.isNotUndefined),
        );
    },
);

const exclusiveScopes = Stream.callback<string | undefined>((queue) => {
    const { scopes } = getHotkeyManager();
    const offerScope = () => {
        Queue.offerUnsafe(queue, scopes.state.exclusive ?? undefined);
    };
    offerScope();
    return Effect.acquireRelease(
        Effect.sync(() => scopes.subscribe(offerScope)),
        (subscription) => Effect.sync(() => subscription.unsubscribe()),
    );
}).pipe(Stream.changes);

const requestOpen = (node: HTMLElement, commandId: string | null) => Message.RequestedOpen({ offers: CommandRegistry.findReachableOffers(node), commandId });

const PaletteTrigger = Mount.makeStream(
    'CommandPaletteTrigger',
    { args: { shortcut: Schema.optional(Shortcuts.Binding), query: Schema.optional(Schema.String), isInline: Schema.Boolean, isOpen: Schema.Boolean, offerIds: Schema.Array(Schema.String), incompleteCommandId: Schema.NullOr(Schema.String) } },
    (node: HTMLElement, args, changes) => {
        const offerChanges = changes.pipe(
            Stream.map(({ isInline, isOpen, offerIds }) => ({ isInline, isOpen, offerIds: isInline ? offerIds : [] })),
            Stream.changes,
            Stream.filter(({ isInline, isOpen }) => isInline || isOpen),
            Stream.mapEffect(() => Effect.yieldNow),
            Stream.map(() => Message.ChangedOffers({ offers: CommandRegistry.findReachableOffers(node) })),
        );
        const formRequests = changes.pipe(
            Stream.map(({ incompleteCommandId }) => incompleteCommandId),
            Stream.changes,
            Stream.filter((commandId) => commandId !== null && commandId !== args.incompleteCommandId),
            Stream.map((commandId) => requestOpen(node, commandId)),
        );
        const propChanges = changes.pipe(
            Stream.mapAccum(Function.constant(args), (previous, next) => [next, [...(next.isInline && next.isOpen && !previous.isOpen ? [requestOpen(node, null)] : []), ...(next.query === undefined || next.query === previous.query ? [] : [Message.ChangedQuery({ query: next.query })])]] as const),
        );
        const getKeys = (hotkey: AppHotkeyBinding | undefined, scope: string | undefined) => (hotkey === undefined ? {} : { open: { hotkey }, ...(scope !== undefined && { openInScope: { hotkey, scope } }) });
        const shortcuts = changes.pipe(
            Stream.map(({ shortcut }) => shortcut),
            Stream.changes,
        );
        const keyChanges = Stream.zipLatestWith(shortcuts, exclusiveScopes, getKeys);
        const keys = getKeys(args.shortcut, getHotkeyManager().scopes.state.exclusive ?? undefined);
        return Shortcuts.listen(keys, { whileModal: true }, keyChanges).pipe(
            Effect.map((presses) =>
                presses.pipe(
                    Stream.map(() => requestOpen(node, null)),
                    Stream.merge(formRequests),
                    Stream.merge(offerChanges),
                    Stream.merge(propChanges),
                ),
            ),
            Stream.unwrap,
        );
    },
);

const findTargetIndex = (action: typeof KeyAction.Type, isRepeat: boolean, { commands, sections, highlightedCommand }: ReturnType<typeof buildListing>): number => {
    const highlightedIndex = highlightedCommand === undefined ? -1 : commands.indexOf(highlightedCommand);
    const sectionStarts = Array.scan(sections, 0, (start, section) => start + section.commands.length).slice(0, -1);
    const sectionIndex = sectionStarts.findLastIndex((start) => start <= highlightedIndex);
    const loop = isRepeat ? 'none' : 'wrap';
    const indexes: Partial<Record.ReadonlyRecord<typeof KeyAction.Type, number | undefined>> = {
        next: ListNavigation.step(highlightedIndex, commands.length - 1, 1, loop),
        previous: ListNavigation.step(highlightedIndex, commands.length - 1, -1, loop),
        nextGroup: sectionStarts[ListNavigation.step(sectionIndex, sectionStarts.length - 1, 1, loop)],
        previousGroup: sectionStarts[ListNavigation.step(sectionIndex, sectionStarts.length - 1, -1, loop)],
        first: 0,
        last: commands.length - 1,
    };
    return indexes[action] ?? highlightedIndex;
};

// --- [COMPONENTS]

const Palette = Part(
    Html.component({
        name: 'CommandPalette',
        props: Schema.Struct({
            placement: Placement,
            open: Schema.optional(Schema.Boolean),
            clearOnEscape: Schema.Boolean,
            shortcut: Schema.optional(Shortcuts.Binding),
            keyBindings: Schema.Array(KeyBinding),
            ...Struct.Record(['root', 'query'], Schema.optional(Schema.String)),
            ...Struct.Record(['recentLimit', 'limit'], Schema.Int),
            matcher: Schema.instanceOf(SearchMatcher),
        }),
        model: Schema.Struct({ open: Schema.Boolean, offers: Schema.NullOr(ReachableOffers), pages: Schema.NonEmptyArray(Page) }),
        message: Message,
        events: OpenEvent,
        reads: { registry: CommandRegistry, ...Localized.reads },
        restore: false,
    }).make({
        init: ($) => {
            const root = rootPage($.props);
            const model = { open: false, offers: null, pages: [root] as const };
            return $.props.placement === 'inline' && $.props.open === true ? $.set(model).run(...takeField(root, root)) : model;
        },
        update: ($, message) => {
            const { pages, offers } = $.model;
            const isInline = $.props.placement === 'inline';
            const isOpen = isInline || ($.props.open ?? $.model.open);
            const page = Array.lastNonEmpty(pages);
            const texts = getTexts($.reads.locale);
            const root = rootPage($.props);
            const listing = buildListing($.reads.registry, offers ?? [], page, $.props, texts);
            const { highlightedCommand, commands, actions, pageCommand } = listing;
            const keepModel = () => $.set($.model);
            const toQueryMessage = (query: string, commandId = page.id, reachableOffers: typeof ReachableOffers.Type = offers ?? []) => CommandRegistry.Message.ChangedQuery({ offerIds: reachableOffers.map(({ offerId }) => offerId), commandId, query });
            const changePage = (change: Partial<typeof Page.Type>) => Array.modifyLastNonEmpty(pages, (current) => ({ ...current, ...change }));
            const revealHighlighted = (nextPage: typeof Page.Type, reachableOffers: typeof ReachableOffers.Type = offers ?? []) => Array.fromNullishOr(buildListing($.reads.registry, reachableOffers, nextPage, $.props, texts).highlightedCommand).map(({ id }) => revealOption(id));
            const showPages = (nextPages: Array.NonEmptyReadonlyArray<typeof Page.Type>) => {
                const nextPage = Array.lastNonEmpty(nextPages);
                const next = $.evolve({ pages: nextPages }).run(focusField, ...revealHighlighted(nextPage));
                return nextPage.id === page.id && nextPage.query === page.query ? next : next.send(CommandRegistry, toQueryMessage(nextPage.query, nextPage.id));
            };
            const openPage = (nextPage: Partial<typeof Page.Type>) => showPages(Array.append(changePage({ highlightedId: highlightedCommand?.id ?? null }), { ...EMPTY_PAGE, ...nextPage }));
            const goBack = (depth = pages.length - 2) => showPages([Array.headNonEmpty(pages), ...Array.tailNonEmpty(pages).slice(0, depth)]);
            const changeQuery = (query: string) => {
                const nextPages = changePage({ query, highlightedId: null, error: null });
                const next = $.evolve({ pages: nextPages }).run(...revealHighlighted(Array.lastNonEmpty(nextPages)));
                return page.kind === 'form' ? next : next.send(CommandRegistry, toQueryMessage(query));
            };
            const highlight = (index: number) => Option.match(Array.get(commands, index), { onNone: keepModel, onSome: ({ id }) => $.evolve({ pages: changePage({ highlightedId: id }) }).run(revealOption(id)) });
            const open = (reachableOffers: typeof ReachableOffers.Type, commandId: string | null) => {
                const commandPages = Array.fromNullishOr(buildIndex($.reads.registry)(reachableOffers).commandsById.get(commandId ?? '')).map(({ id, isMenu }) => ({ ...EMPTY_PAGE, id, kind: isMenu ? ('list' as const) : ('form' as const) }));
                const nextPages: Array.NonEmptyReadonlyArray<typeof Page.Type> = [root, ...commandPages];
                const active = Array.lastNonEmpty(nextPages);
                return $.set({ open: true, offers: reachableOffers, pages: nextPages })
                    .run(selectField, ...revealHighlighted(active, reachableOffers))
                    .send(CommandRegistry, toQueryMessage(active.query, active.id, reachableOffers))
                    .emit(OpenEvent.ChangedOpen({ open: true }));
            };
            const openDialog = (reachableOffers: typeof ReachableOffers.Type, commandId: string | null) => (isOpen && offers !== null ? keepModel() : open(offers ?? reachableOffers, commandId));
            const close = () => (isInline ? showPages([root]) : $.evolve({ open: false }).emit(OpenEvent.ChangedOpen({ open: false })));
            const escape = () => {
                const leavePage = () => (pages.length > 1 ? goBack() : close());
                return page.query === '' || !$.props.clearOnEscape ? leavePage() : changeQuery('');
            };
            const toggleActions = () => {
                const toggle = () => (page.kind === 'list' ? Option.match(Array.head(actions), { onNone: close, onSome: ({ parentId }) => openPage({ id: parentId, kind: 'actions' }) }) : goBack());
                return isOpen ? toggle() : open(offers ?? [], null);
            };
            const run = ({ id, checked }: OfferedCommand, values: typeof FormValues.Type) => {
                const request = CommandRegistry.Message.RequestedRun({ offerIds: (offers ?? []).map(({ offerId }) => offerId), commandId: id, values });
                const dispatch = () => (isInline && page.kind !== 'list' ? goBack().send(CommandRegistry, request) : $.send(CommandRegistry, request));
                const start = () => (isInline || checked !== undefined ? dispatch() : close().run(Command.map(HtmlCommand.WaitForPaint.make({}), () => Message.PaintedClosed({ request }))));
                return isOpen ? start() : keepModel();
            };
            const showNextField = ({ id }: OfferedCommand, values: typeof FormValues.Type) => (page.kind === 'form' ? $.evolve({ pages: changePage({ values, query: '', error: null }) }) : openPage({ id, kind: 'form', values }));
            const submitValues = (command: OfferedCommand, values: typeof FormValues.Type) => (CommandRegistry.nextField(command.form, values) === undefined ? run(command, values) : showNextField(command, values));
            const submitField = (command: OfferedCommand) => {
                const name = listing.field?.name ?? '';
                return Option.match(command.form?.validate(name, page.query) ?? Option.none(), { onNone: () => submitValues(command, { ...page.values, [name]: page.query }), onSome: (error) => $.evolve({ pages: changePage({ error }) }) });
            };
            const select = (command: OfferedCommand | undefined) =>
                UndefinedOr.match(UndefinedOr.map(command, listing.findRunnable), {
                    onUndefined: keepModel,
                    onDefined: (runnable) => {
                        const first = command !== undefined && listing.isFallback(command) ? command.form?.fields[0] : undefined;
                        return runnable.isMenu ? openPage({ id: runnable.id }) : submitValues(runnable, first === undefined ? {} : { [first.name]: page.query.trim() });
                    },
                });
            const selectHighlighted = () => (highlightedCommand === undefined && page.kind === 'form' && pageCommand !== undefined ? submitField(pageCommand) : select(highlightedCommand));
            return Message.match(message, {
                RequestedOpen: ({ offers: reachableOffers, commandId }) => (isInline ? $.evolve({ offers: reachableOffers }).run(...takeField(page, root)) : openDialog(reachableOffers, commandId)),
                ChangedOffers: ({ offers: reachableOffers }) => {
                    const showOffers = () => (isInline ? $.evolve({ offers: reachableOffers }) : openDialog(reachableOffers, null));
                    return isOpen ? showOffers() : keepModel();
                },
                RequestedClose: close,
                FinishedClosing: () => (isOpen ? keepModel() : $.set({ open: false, offers: null, pages: [root] })),
                ChangedQuery: ({ query }) => changeQuery(query),
                PressedKey: ({ action, isRepeat }) =>
                    Match.value(action).pipe(
                        Match.when('select', selectHighlighted),
                        Match.when('actions', toggleActions),
                        Match.when('back', () => goBack()),
                        Match.when('escape', escape),
                        Match.orElse((navigation) => highlight(findTargetIndex(navigation, isRepeat, listing))),
                    ),
                HighlightedOption: ({ id }) => $.evolve({ pages: changePage({ highlightedId: id }) }),
                SelectedOption: ({ id }) => select([...actions, ...commands].find((command) => command.id === id)),
                ClickedBreadcrumb: ({ depth }) => goBack(depth),
                PaintedClosed: ({ request }) => $.send(CommandRegistry, request),
            });
        },
        parts: (p, { open, offers, pages }) => {
            const { keyBindings, placement, shortcut } = p.props;
            const { registry, locale } = p.reads;
            const isInline = placement === 'inline';
            const isDialogOpen = !isInline && (p.props.open ?? open) && offers !== null;
            const isOpen = isInline || isDialogOpen;
            const sharedTexts = Localized.text(locale);
            const texts = getTexts(locale);
            const page = Array.lastNonEmpty(pages);
            const buildList = (listPage: typeof Page.Type) => {
                const listing = buildListing(registry, offers ?? [], listPage, p.props, texts);
                return { ...listing, title: listing.pageCommand?.label ?? texts.commands, key: `${listPage.kind}:${listPage.id}`, kind: listPage.kind, isInert: listPage !== page, highlightedId: listing.highlightedCommand?.id };
            };
            const list = buildList(page);
            const lists = [...(page.kind === 'list' ? [] : pages.slice(-2, -1).map(buildList)), list];
            const { highlightedCommand, runnableCommand, commands, actions, commandsById, hiddenCount, resultCount, isLoading, hasFailed, hasNoMatch, isLoadingFirstResults, pageCommand, field } = list;
            const defaultCommand = (field && pageCommand) ?? runnableCommand;
            const quickActions = actions.filter((action) => action.quick && action.id !== defaultCommand?.id);
            const commandShortcuts = commands.flatMap(shortcutsOf);
            const enabledHotkeys = isOpen ? [...actions.flatMap(shortcutsOf), ...commandShortcuts] : [];
            const visibleShortcuts = Array.dedupeWith(commandShortcuts, (left, right) => Shortcuts.overlaps(left.hotkey, right.hotkey));
            const commandBindings = list.hotkeys.filter((commandHotkey) => !keyBindings.some(({ hotkey }) => Shortcuts.overlaps(hotkey, commandHotkey))).map((hotkey) => ({ hotkey }));
            const scope = p.id('scope');
            const statusId = p.id('status');
            const getPartId = ({ key }: { readonly key: string }, part: string, id = '') => p.id(part, `${key}/${id}`);
            const noResults = hasNoMatch ? texts.noResultsFor(page.query.trim()) : sharedTexts.noResults;
            const isEmpty = page.kind !== 'form' && (hasNoMatch || commands.length === 0);
            const statusText = [page.error ?? undefined, isLoadingFirstResults ? texts.loading : undefined, hasFailed ? texts.loadFailed : undefined, isEmpty ? noResults : undefined, hiddenCount > 0 ? texts.moreResults(hiddenCount) : undefined].find(Predicate.isNotUndefined);
            const listAnnouncement = [
                pages.length > 1 ? list.title : undefined,
                isLoading ? texts.loading : undefined,
                hasFailed ? texts.loadFailed : undefined,
                isLoadingFirstResults || (hasFailed && resultCount === 0) ? undefined : sharedTexts.results(resultCount),
                hasNoMatch && !isLoadingFirstResults && !hasFailed ? noResults : undefined,
            ];
            const announcement = page.kind === 'form' ? [pageCommand?.label, field?.title, page.error ?? undefined] : listAnnouncement;
            return p.child(Dialog, {
                props: { open: isDialogOpen },
                onEmit: { RequestedClose: () => Message.RequestedClose(), RequestedOpen: () => undefined, Settled: (event) => (event.open ? undefined : Message.FinishedClosing()) },
                parts: (dialog) => ({
                    dialog,
                    texts: { ...sharedTexts, ...texts },
                    lists,
                    title: list.title,
                    isInline,
                    isLoading,
                    highlightedCommand,
                    defaultCommand,
                    quickActions,
                    hasActions: actions.length > 0 || page.kind === 'actions',
                    kind: page.kind,
                    fieldTitle: field?.title,
                    statusText,
                    announcement: announcement.filter(Predicate.isNotUndefined).join(', '),
                    breadcrumbs: pages.slice(1, page.kind === 'list' ? undefined : -1).map(({ id }, depth) => ({ depth, title: commandsById.get(id)?.label ?? '' })),
                    hasVisibleShortcut: (id: string) => visibleShortcuts.some((visibleShortcut) => visibleShortcut.id === id),
                    trigger: p.part('span', (b) => b.attr('hidden', '').onMount(PaletteTrigger({ shortcut, query: p.props.query, isInline, isOpen: p.props.open === true, offerIds: registry.offers.map(({ id }) => id), incompleteCommandId: registry.incompleteCommandId }))),
                    frame: p.part('div', (b) => b.onMount(KeyScope({ scope, ...(!isInline && { active: isOpen, exclusive: true }) }))),
                    field: p.part('input', (b) =>
                        b
                            .ref(FieldRef)
                            .attrs({ autocomplete: 'off', autocorrect: 'off', autocapitalize: 'none', spellcheck: 'false', enterkeyhint: 'go' })
                            .attrs(
                                page.kind === 'form'
                                    ? { 'aria-invalid': page.error === null ? undefined : 'true', 'aria-describedby': page.error === null ? undefined : statusId }
                                    : {
                                          role: 'combobox',
                                          'aria-autocomplete': 'list',
                                          'aria-haspopup': 'listbox',
                                          'aria-expanded': `${commands.length > 0}`,
                                          'aria-controls': commands.length === 0 ? undefined : getPartId(list, 'list'),
                                          'aria-activedescendant': highlightedCommand === undefined ? undefined : getPartId(list, 'option', highlightedCommand.id),
                                      },
                            )
                            .value(page.query)
                            .on('input', ({ value }) => Message.ChangedQuery({ query: value }))
                            .onMount(FieldShortcuts({ bindings: [...keyBindings, ...commandBindings], enabledHotkeys, isNested: pages.length > 1, isOpen, scope, clearOnEscape: p.props.clearOnEscape })),
                    ),
                    breadcrumb: p.part('button', (b, depth: number) => b.attrs({ type: 'button' }).on('click', Message.ClickedBreadcrumb({ depth }))),
                    list: p.part('div', (b, commandList: (typeof lists)[number]) =>
                        b
                            .attrs({ id: getPartId(commandList, 'list'), role: 'listbox', 'aria-label': commandList.title, 'aria-busy': commandList.isLoading ? 'true' : undefined, inert: commandList.isInert ? '' : undefined })
                            .on('mousedown', () => undefined, { preventDefault: 'always' })
                            .onMount(Hover({ item: OPTION_ATTRIBUTE, current: commandList.highlightedId, popup: UndefinedOr.map(quickActions[0], ({ id }) => `#${getPartId(commandList, 'quick', id)}`) }).pipe(Mount.map(Option.match({ onNone: () => Component.noop, onSome: (id) => Message.HighlightedOption({ id }) })))),
                    ),
                    section: p.part('div', (b, commandList: (typeof lists)[number], index: number, hasLabel: boolean) => b.attrs({ role: hasLabel ? 'group' : 'presentation', 'aria-labelledby': hasLabel ? getPartId(commandList, 'section-label', `${index}`) : undefined })),
                    sectionLabel: p.part('div', (b, commandList: (typeof lists)[number], index: number) => b.attrs({ id: getPartId(commandList, 'section-label', `${index}`), 'aria-hidden': 'true' })),
                    option: p.part('div', (b, commandList: (typeof lists)[number], command: OfferedCommand) => {
                        const { id, checked, disabledReason, description } = command;
                        return b
                            .ref(OptionRef.at(id))
                            .attrs({
                                id: getPartId(commandList, 'option', id),
                                role: 'option',
                                [OPTION_ATTRIBUTE]: id,
                                ...commandAttrs(command),
                                'data-highlighted': commandList.highlightedId === id ? '' : undefined,
                                'aria-selected': `${commandList.highlightedId === id}`,
                                'aria-checked': checked === undefined ? undefined : `${checked}`,
                                'aria-describedby': (disabledReason ?? description) === undefined ? undefined : getPartId(commandList, 'description', id),
                            })
                            .on('click', Message.SelectedOption({ id }));
                    }),
                    description: p.part('span', (b, commandList: (typeof lists)[number], id: string) => b.attrs({ id: getPartId(commandList, 'description', id), 'aria-hidden': 'true' })),
                    status: p.part('p', (b) => b.attr('id', statusId)),
                    selectButton: p.part('button', (b) => b.attrs({ type: 'button', 'aria-disabled': defaultCommand === undefined ? 'true' : undefined }).on('click', Message.PressedKey({ action: 'select', isRepeat: false }))),
                    quickButton: p.part('button', (b, command: OfferedCommand) => b.attrs({ type: 'button', id: getPartId(list, 'quick', command.id), ...commandAttrs(command) }).on('click', Message.SelectedOption({ id: command.id }))),
                    actionsButton: p.part('button', (b) => b.attrs({ type: 'button', 'aria-expanded': `${page.kind === 'actions'}` }).on('click', Message.PressedKey({ action: 'actions', isRepeat: false }))),
                }),
            });
        },
    }),
);

const draw = <Msg, R = never>(
    h: Html.H<Msg>,
    {
        placement = 'dialog',
        shortcut,
        placeholder,
        fieldType = 'text',
        fieldLeading,
        fieldTrailing,
        descriptionPlacement = 'block',
        clearOnEscape = true,
        root,
        query,
        open,
        onOpen,
        leading,
        trailing,
        preview,
        view,
        matcher = SearchMatcher.default,
        recentLimit = 5,
        limit = 100,
        key = 'command-palette',
    }: {
        readonly placement?: typeof Placement.Type;
        readonly shortcut?: typeof Shortcuts.Binding.Type;
        readonly placeholder?: string;
        readonly fieldType?: 'text' | 'search' | 'url';
        readonly fieldLeading?: View.Input<Msg, R>;
        readonly fieldTrailing?: View.Input<Msg, R>;
        readonly descriptionPlacement?: 'inline' | 'block';
        readonly clearOnEscape?: boolean;
        readonly root?: string | undefined;
        readonly query?: string | undefined;
        readonly open?: boolean | undefined;
        readonly onOpen?: (open: boolean) => Msg;
        readonly leading?: (command: OfferedCommand) => View.Input<Msg, R>;
        readonly trailing?: (command: OfferedCommand) => View.Input<Msg, R>;
        readonly preview?: (command: OfferedCommand) => View.Input<Msg, R>;
        readonly view?: (palette: Component.Headless.Parts<typeof Palette>) => View.Content<Msg, R>;
        readonly matcher?: SearchMatcher;
        readonly recentLimit?: number;
        readonly limit?: number;
        readonly key?: string;
    } = {},
): View.Child<Msg, Component.Shared.Of<typeof CommandRegistry> | R> => {
    const keyBindings = Record.toEntries({ ...DEFAULT_KEYS, actions: shortcut === undefined ? DEFAULT_KEYS.actions : [shortcut] }).flatMap(([action, hotkeys]) => hotkeys.map((hotkey) => ({ action, hotkey })));
    const drawShortcut = (keys: typeof Shortcuts.Binding.Type) => h.span.attr('aria-hidden', 'true').children(DisplayShortcut(h, { keys }));
    const drawKey = (action: typeof KeyAction.Type) =>
        UndefinedOr.map(
            keyBindings.find((binding) => binding.action === action),
            ({ hotkey }) => drawShortcut(hotkey),
        );
    return Palette(h, {
        key,
        props: { placement, open, shortcut, keyBindings, root, query, recentLimit, limit, matcher, clearOnEscape },
        onEmit: { ChangedOpen: (change) => onOpen?.(change.open) },
        view:
            view ??
            ((palette) => {
                const { dialog, texts, lists, highlightedCommand, defaultCommand, kind, breadcrumbs, fieldTitle, statusText } = palette;
                const fieldLabel = fieldTitle ?? placeholder;
                const field = palette.field(h.input.key('field').attrs({ type: kind === 'list' ? fieldType : 'text', 'aria-label': fieldLabel ?? texts.search, placeholder: fieldLabel ?? texts.searchPlaceholder }));
                const drawSlot = (element: () => ReturnType<Html.H<Msg>['span' | 'aside']['attr']>, ...inputs: readonly View.Input<Msg, R>[]) => Array.match(View.children(inputs), { onEmpty: () => undefined, onNonEmpty: (nodes) => View.withContent(element(), nodes) });
                const drawOption = (list: (typeof lists)[number], command: (typeof lists)[number]['commands'][number]) => {
                    const { id, label, disabledReason, parentLabel, shortcut: commandShortcut } = command;
                    const description = disabledReason ?? command.description;
                    return palette.option(Part(h.div, 'item').key(id), list, command).children(
                        drawSlot(() => Part(h.span, 'CommandPalette-leading').attr('aria-hidden', 'true'), leading?.(command)),
                        Part(h.span, 'CommandPalette-text').children(
                            h.span.class('part-CommandPalette-label').children(SearchMatcher.segments(label, list.getMatchRanges(command)).map(({ text, matched }, index) => (matched ? h.mark.key(`${index}`).children(text) : text))),
                            description === undefined ? undefined : palette.description(h.span, list, id).children(description),
                        ),
                        drawSlot(
                            () => Part(h.span, 'CommandPalette-trailing'),
                            parentLabel === undefined || parentLabel === list.pageCommand?.label ? undefined : Part(h.span, 'description').class('part-CommandPalette-parent').attr('aria-hidden', 'true').children(parentLabel),
                            trailing?.(command),
                            commandShortcut !== undefined && (palette.hasVisibleShortcut(id) || list.kind === 'actions') ? drawShortcut(commandShortcut) : undefined,
                        ),
                    );
                };
                const frame = palette.frame(h.div.attrs({ 'data-layout-content': '', 'data-description-placement': descriptionPlacement })).children(
                    h.div.class('part-CommandPalette-header').children(
                        drawSlot(() => Part(h.span.class('part-leading'), 'CommandPalette-fieldLeading').attr('aria-hidden', 'true'), fieldLeading),
                        breadcrumbs.map(({ depth, title }) =>
                            palette
                                .breadcrumb(
                                    Part(h.button, 'button')
                                        .key(`${depth}`)
                                        .attr('aria-label', texts.backTo({ page: title })),
                                    depth,
                                )
                                .children(title),
                        ),
                        kind === 'list' ? undefined : Part(h.span, 'badge').key('command').children(palette.title),
                        palette.isInline ? field : dialog.initialFocus(field),
                        drawSlot(() => Part(h.span.class('part-trailing'), 'CommandPalette-fieldTrailing'), fieldTrailing),
                    ),
                    h.div.attrs({ class: 'part-CommandPalette-progress', 'data-breathe': palette.isLoading ? '' : undefined, 'aria-hidden': 'true' }),
                    h.div.class('part-CommandPalette-body').children(
                        lists
                            .filter(({ sections }) => sections.length > 0)
                            .map((list) =>
                                palette
                                    .list(
                                        Part(h.div, 'scroller')
                                            .class(list.kind === 'actions' && 'part-popup')
                                            .key(list.key)
                                            .attrs({ 'data-kind': list.kind, 'data-presence': 'added' }),
                                        list,
                                    )
                                    .children(
                                        list.sections.map(({ title, commands }, index) =>
                                            palette.section(h.div.key(`${index}`), list, index, title !== undefined).children(title === undefined ? undefined : palette.sectionLabel(Part(h.div, 'description'), list, index).children(title), ...commands.map((command) => drawOption(list, command))),
                                        ),
                                    ),
                            ),
                        preview === undefined || highlightedCommand === undefined || kind !== 'list' ? undefined : drawSlot(() => Part(h.aside, 'scroller').class('part-CommandPalette-preview').key('preview').attr('aria-label', highlightedCommand.label), preview(highlightedCommand)),
                    ),
                    statusText === undefined ? undefined : palette.status(Part(h.p, 'description')).children(statusText),
                    h.output.attr('data-visually-hidden', '').children(palette.announcement),
                    h.div
                        .class('part-CommandPalette-footer')
                        .on('mousedown', () => undefined, { preventDefault: 'always' })
                        .children(
                            palette.selectButton(Part(h.button, 'button')).children(h.span.children(defaultCommand?.label ?? highlightedCommand?.disabledReason ?? texts.noResults), drawKey('select')),
                            palette.quickActions.map((action) => palette.quickButton(Part(h.button, 'button').key(action.id), action).children(h.span.children(action.label), UndefinedOr.map(action.shortcut, drawShortcut))),
                            palette.hasActions ? palette.actionsButton(Part(h.button, 'button')).children(h.span.children(texts.actions), drawKey('actions')) : undefined,
                        ),
                );
                return h.div.children(
                    palette.trigger(h.span),
                    palette.isInline
                        ? h.section.attrs({ class: 'part-CommandPalette-inline', 'aria-label': texts.commands }).children(frame)
                        : dialog
                              .portal(h.div)
                              ?.children(
                                  dialog.backdrop(h.div.attr('data-presence', '')),
                                  dialog
                                      .viewport(h.div.onMount(LayoutTransition({ size: 'surface', selector: ':scope > :not([data-starting-style], [data-ending-style])' })))
                                      .children(dialog.popup(Part(h.div, 'popup').attr('data-presence', '')).children(dialog.title(h.h2.attr('data-visually-hidden', '')).children(texts.commands), frame)),
                              ),
                );
            }),
    });
};

const CommandPalette = Object.assign(draw, { reserved: Object.freeze(Record.values(DEFAULT_KEYS).flat()) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { CommandPalette };
