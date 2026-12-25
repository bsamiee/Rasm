import type { Format } from '@rasm/intl/format';
import { LocaleKey } from '@rasm/intl/locale-key';
import { translate } from '@rasm/intl/translate';
import { SearchMatcher } from '@rasm/search/matcher';
import { KeyScope } from '@rasm/web-interaction/keyboard/scope';
import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { Hover } from '@rasm/web-interaction/pointer/hover';
import { type AppHotkeyBinding, formatForAria, getHotkeyManager, isHotkeySequence, parseHotkey, resolveHotkeys } from '@tanstack/hotkeys';
import { Array, Effect, Equal, Function, Match, MutableRef, Number, Option, Predicate, Queue, Record, Schema, Stream, String, Struct, UndefinedOr } from 'effect';
import { Command, Component, Mount, UiSchema, type View } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { Dialog, ListNavigation } from 'effect/ui/kit';
import { CommandRegistry, type RegisteredCommand } from '#/commands/registry';
import { decorate } from '#/decorate';
import { DisplayShortcut } from '#/display/shortcut';
import { LocaleProvider } from '#/localization';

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
} as const satisfies Record.ReadonlyRecord<string, readonly AppHotkeyBinding[]>;

const OPTION_ATTRIBUTE = 'data-command-option';

const ROOT_PAGE = { id: '', kind: 'list', query: '', highlightedId: null, values: {}, error: null } as const;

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

// --- [TYPES] ---------------------------------------------------------------------------

const KeyAction = Schema.Literals([...Record.keys(DEFAULT_KEYS), 'actions']);

const Hotkeys = Schema.Array(CommandRegistry.HotkeySchema);

const KeyBinding = Schema.Struct({ hotkey: CommandRegistry.HotkeySchema, action: KeyAction });

const FormValues = Schema.Record(Schema.String, Schema.String);

const Page = Schema.Struct({ id: Schema.String, kind: Schema.Literals(['list', 'actions', 'form']), query: Schema.String, highlightedId: Schema.NullOr(Schema.String), values: FormValues, error: Schema.NullOr(Schema.String) });

const ReachableOffers = Schema.Array(Schema.Struct({ offerId: Schema.String, isScoped: Schema.Boolean }));

const RunRequest = Schema.Struct({ offerId: Schema.String, commandId: Schema.String, values: FormValues });

const Placement = Schema.Literals(['dialog', 'inline']);

const Message = UiSchema.TaggedEnum({
    RequestedOpen: { offers: ReachableOffers, formCommandId: Schema.NullOr(Schema.String) },
    ChangedOffers: { offers: ReachableOffers },
    RequestedClose: {},
    FinishedClosing: {},
    ChangedQuery: { query: Schema.String },
    PressedKey: { action: KeyAction, isRepeat: Schema.Boolean },
    PressedShortcut: { hotkey: CommandRegistry.HotkeySchema },
    HighlightedOption: { id: Schema.String },
    ClickedOption: { id: Schema.String },
    ClickedBreadcrumb: { depth: Schema.Int },
    ClickedSelect: {},
    ClickedActions: {},
    PaintedClosed: { request: RunRequest },
});

const OpenEvent = UiSchema.TaggedEnum({ ChangedOpen: { open: Schema.Boolean } });

type RegistryValue = Component.Shared.Value<typeof CommandRegistry>;

interface OfferedCommand extends RegisteredCommand {
    readonly offerId: string;
}

interface Section {
    readonly title: string | undefined;
    readonly commands: readonly OfferedCommand[];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const FieldRef = Html.ref('CommandField', 'input');

const OptionRef = Html.ref('CommandOption', 'div');

// --- [LISTING]

const parseChords = (hotkey: AppHotkeyBinding) => resolveHotkeys(hotkey).flatMap((resolved) => (isHotkeySequence(resolved) ? [] : [parseHotkey(resolved)].flat()));

const isTypedText = (hotkey: AppHotkeyBinding): boolean => !parseChords(hotkey).some(({ ctrl, meta, alt, key = '' }) => ctrl || meta || alt || key.length > 1);

const rankCommands = SearchMatcher.default.rank({
    fields: {
        label: { value: ({ label }: OfferedCommand) => label, weight: 3 },
        keywords: { value: ({ keywords = [] }: OfferedCommand) => keywords, weight: 2 },
        parentLabel: { value: ({ parentLabel = '' }: OfferedCommand) => parentLabel },
        group: { value: ({ group = '' }: OfferedCommand) => group },
        description: { value: ({ description = '' }: OfferedCommand) => description, initials: false },
    },
});

const listOfferedCommands = Function.memoize(({ id, commands }: RegistryValue['offers'][number]): readonly OfferedCommand[] => commands.map((command) => ({ ...command, offerId: id })));

const buildIndex = Function.memoize(({ offers, recentIds }: RegistryValue) =>
    Function.memoize((reachableOffers: typeof ReachableOffers.Type) => {
        const offersById = new Map(offers.map((offer) => [offer.id, offer] as const));
        const lists = reachableOffers.flatMap(({ offerId, isScoped }) => Array.fromNullishOr(offersById.get(offerId)).map((offer) => ({ commands: listOfferedCommands(offer), isScoped })));
        const commandsById = new Map(
            lists
                .flatMap(({ commands }) => commands)
                .toReversed()
                .map((command) => [command.id, command] as const),
        );
        const commands = lists.flatMap((list) => list.commands).filter((command) => commandsById.get(command.id) === command);
        const recentCommands = recentIds.flatMap((id) => Array.fromNullishOr(commandsById.get(id)));
        const searchableCommands = [...new Set([...recentCommands, ...commands])].filter(({ isQueryResult }) => !isQueryResult);
        const queryResults = commands.filter(({ isQueryResult }) => isQueryResult);
        const sources = commands.filter(({ handlesQuery }) => handlesQuery);
        const collectIds = (members: readonly OfferedCommand[]) => new Set([...members.map(({ id }) => id), ...members.slice(0, 1).map(() => '')]);
        return {
            commandsById,
            recentCommands,
            scopedCommands: new Set(lists.flatMap((list) => (list.isScoped ? list.commands : []))),
            formCommands: commands.filter(({ form }) => form !== undefined),
            hotkeys: Array.dedupeWith([...new Set(commands.flatMap((command) => [command, ...command.actions]).flatMap(({ shortcut }) => Array.fromNullishOr(shortcut).filter((hotkey) => !isTypedText(hotkey))))], CommandRegistry.isSameHotkey),
            childrenById: Map.groupBy(commands, ({ parentId }) => parentId),
            searchableById: Map.groupBy(searchableCommands, ({ parentId }) => parentId).set('', searchableCommands),
            queryResultsById: Map.groupBy(queryResults, ({ parentId }) => parentId).set('', queryResults),
            loadingIds: collectIds(sources.filter(({ busy }) => busy)),
            failedIds: collectIds(sources.filter(({ busy, hasFailed }) => hasFailed && !busy)),
        };
    }),
);

const isEnabled = ({ disabled, busy }: Pick<RegisteredCommand, 'disabled' | 'busy'>): boolean => !disabled && !busy;

const groupCommands = (commands: readonly OfferedCommand[]): readonly Section[] => [...Map.groupBy(commands, ({ group }) => group)].map(([title, members]) => ({ title, commands: members }));

const listActions = ({ offerId, actions }: OfferedCommand): readonly OfferedCommand[] => actions.map((action) => ({ ...action, offerId, group: undefined }));

const findRunnable = (command: OfferedCommand, actionId = command.defaultActionId) => (actionId === undefined ? [command] : listActions(command).filter(({ id }) => id === actionId)).find(isEnabled);

const buildListing = (registry: RegistryValue, reachableOffers: typeof ReachableOffers.Type, { id, kind, query, highlightedId }: typeof Page.Type, { recentLimit, limit }: { readonly recentLimit: number; readonly limit: number }, texts: ReturnType<typeof getTexts>) => {
    const index = buildIndex(registry)(reachableOffers);
    const text = query.trim();
    const isSearching = kind !== 'form' && String.isNonEmpty(text);
    const pageCommand = index.commandsById.get(id);
    const actions = kind === 'actions' && pageCommand !== undefined ? listActions(pageCommand) : undefined;
    const matches = isSearching ? rankCommands(actions ?? index.searchableById.get(id) ?? [], text) : [];
    const visibleMatches = matches.slice(0, limit);
    const rangesByCommand = new Map(visibleMatches.map(({ item, ranges }) => [item, ranges] as const));
    const results = [...visibleMatches.map(({ item }) => item), ...(isSearching && actions === undefined ? (index.queryResultsById.get(id) ?? []) : [])];
    const acceptsText = ({ form }: OfferedCommand) => form?.fields.slice(0, 1).every(({ name }) => Option.isNone(form.validate(name, text))) === true;
    const fallbackCommands = isSearching && actions === undefined ? index.formCommands.filter((command) => !results.includes(command) && acceptsText(command)) : [];
    const pageCommands = kind === 'form' ? [] : (actions ?? index.childrenById.get(id) ?? []);
    const recentCommands = id === '' ? index.recentCommands.filter((command) => !index.scopedCommands.has(command)).slice(0, recentLimit) : [];
    const defaultSections = [...groupCommands(pageCommands.filter((command) => index.scopedCommands.has(command))), { title: texts.recent, commands: recentCommands }, ...groupCommands(pageCommands.filter((command) => !index.scopedCommands.has(command) && !recentCommands.includes(command)))];
    const sections = isSearching ? [...groupCommands(results.slice(0, limit)), { title: texts.useQueryWith(text), commands: fallbackCommands }] : defaultSections;
    const visibleSections = Array.mapAccum(sections, limit, (remaining, { title, commands: members }): readonly [number, Section] => [Math.max(0, remaining - members.length), { title, commands: members.slice(0, remaining) }])[1].filter((section) => section.commands.length > 0);
    const commands = visibleSections.flatMap((section) => section.commands);
    const resultCount = isSearching ? matches.length + results.length - visibleMatches.length : Number.sumAll(defaultSections.map((section) => section.commands.length));
    const hasNoMatch = isSearching && resultCount === 0;
    const candidates = hasNoMatch ? commands : commands.filter((command) => !fallbackCommands.includes(command));
    const asksSources = actions === undefined && (id !== '' || isSearching);
    const isLoading = asksSources && index.loadingIds.has(id);
    return {
        highlightedCommand: commands.find((command) => command.id === highlightedId) ?? candidates.find(isEnabled) ?? candidates[0],
        pageCommand,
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

const REPEATING_ACTIONS: ReadonlySet<string> = new Set(['next', 'previous', 'nextGroup', 'previousGroup']);

const canHandleKey = (action: typeof KeyAction.Type, hotkey: AppHotkeyBinding, { isEmpty, isNested, isOpen }: { readonly isEmpty: boolean; readonly isNested: boolean; readonly isOpen: boolean }): boolean => {
    const leavesCaret = isEmpty || parseChords(hotkey).some(({ ctrl, meta }) => ctrl || meta);
    const conditions: Partial<Record.ReadonlyRecord<typeof KeyAction.Type, boolean>> = { first: leavesCaret, last: leavesCaret, back: isEmpty && isNested, escape: !isEmpty || isNested };
    return isOpen && (conditions[action] ?? true);
};

const FieldArgs = Schema.Struct({ bindings: Schema.Array(KeyBinding), hotkeys: Hotkeys, enabledHotkeys: Hotkeys, ...Struct.Record(['isNested', 'isOpen'], Schema.Boolean), scope: Schema.String });

const listenToListKeys = (node: HTMLInputElement, args: typeof FieldArgs.Type, changes: Stream.Stream<typeof FieldArgs.Type>) => {
    const latestArgs = MutableRef.make(args);
    const getBinding = (id: string) => Array.get(MutableRef.get(latestArgs).bindings, globalThis.Number(id));
    const getKeys = ({ bindings, scope }: typeof args) => Record.fromEntries(bindings.map(({ hotkey, action }, index) => [`${index}`, { hotkey, scope, options: { conflictBehavior: 'allow' as const, requireReset: !REPEATING_ACTIONS.has(action) } }]));
    const keyChanges = changes.pipe(
        Stream.map((nextArgs) => getKeys(MutableRef.setAndGet(latestArgs, nextArgs))),
        Stream.changesWith((left, right) => Equal.equals(left, right)),
    );
    const accepts = (id: string) => Option.exists(getBinding(id), ({ action, hotkey }) => canHandleKey(action, hotkey, { ...MutableRef.get(latestArgs), isEmpty: node.value === '' }));
    return Shortcuts.listen(getKeys(args), { target: node, accepts }, keyChanges).pipe(Effect.map(Stream.flatMap(({ id, repeat }) => Stream.fromIterable(Option.toArray(getBinding(id)).map(({ action }) => Message.PressedKey({ action, isRepeat: repeat }))))));
};

const listenToCommandKeys = (node: HTMLInputElement, args: typeof FieldArgs.Type, changes: Stream.Stream<typeof FieldArgs.Type>) => {
    const latestArgs = MutableRef.make(args);
    const getHotkey = (id: string) => Array.get(MutableRef.get(latestArgs).hotkeys, globalThis.Number(id));
    const getKeys = ({ hotkeys, scope }: typeof args) => Record.fromEntries(hotkeys.map((hotkey, index) => [`${index}`, { hotkey, scope, options: { conflictBehavior: 'allow' as const } }]));
    const keyChanges = changes.pipe(
        Stream.map((nextArgs) => getKeys(MutableRef.setAndGet(latestArgs, nextArgs))),
        Stream.changesWith((left, right) => Equal.equals(left, right)),
    );
    const canRunHotkey = (hotkey: AppHotkeyBinding) => (node.value === '' || !Shortcuts.editsText(hotkey)) && MutableRef.get(latestArgs).enabledHotkeys.some((enabledHotkey) => CommandRegistry.isSameHotkey(enabledHotkey, hotkey));
    return Shortcuts.listen(getKeys(args), { target: node, accepts: (id) => Option.exists(getHotkey(id), canRunHotkey) }, keyChanges).pipe(Effect.map(Stream.flatMap(({ id }) => Stream.fromIterable(Option.toArray(getHotkey(id)).map((hotkey) => Message.PressedShortcut({ hotkey }))))));
};

const FieldShortcuts = Mount.makeStream('CommandFieldShortcuts', { args: FieldArgs }, (node: HTMLInputElement, args, changes) => Stream.unwrap(Effect.map(Effect.all([listenToListKeys(node, args, changes), listenToCommandKeys(node, args, changes)]), ([listKeys, commandKeys]) => Stream.merge(listKeys, commandKeys))));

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

const requestOpen = (node: HTMLElement, formCommandId: string | null) => Message.RequestedOpen({ offers: CommandRegistry.findReachableOffers(node), formCommandId });

const listenToPaletteKey = (node: HTMLElement, shortcut: AppHotkeyBinding | undefined, shortcuts: Stream.Stream<AppHotkeyBinding | undefined>) => {
    const getKeys = (hotkey: AppHotkeyBinding | undefined, scope: string | undefined) => (hotkey === undefined ? {} : { open: { hotkey }, ...(scope !== undefined && { openInScope: { hotkey, scope } }) });
    const keyChanges = Stream.zipLatestWith(
        Stream.changesWith(shortcuts, (left, right) => Equal.equals(left, right)),
        exclusiveScopes,
        getKeys,
    );
    return Effect.map(
        Shortcuts.listen(getKeys(shortcut, getHotkeyManager().scopes.state.exclusive ?? undefined), { whileModal: true }, keyChanges),
        Stream.map(() => requestOpen(node, null)),
    );
};

const PaletteTrigger = Mount.makeStream('CommandPaletteTrigger', { args: { shortcut: Schema.optional(CommandRegistry.HotkeySchema), isInline: Schema.Boolean, isOpen: Schema.Boolean, offerIds: Schema.Array(Schema.String), incompleteCommandId: Schema.NullOr(Schema.String) } }, (node: HTMLElement, args, changes) => {
    const offerChanges = changes.pipe(
        Stream.map(({ isInline, isOpen, offerIds }) => ({ isInline, isOpen, offerIds: isInline ? offerIds : [] })),
        Stream.changesWith((left, right) => Equal.equals(left, right)),
        Stream.filter(({ isInline, isOpen }) => isInline || isOpen),
        Stream.mapEffect(({ isInline }) => Effect.as(Effect.yieldNow, isInline)),
        Stream.map((isInline) => (isInline ? Message.ChangedOffers({ offers: CommandRegistry.findReachableOffers(node) }) : requestOpen(node, null))),
    );
    const formRequests = changes.pipe(
        Stream.map(({ incompleteCommandId }) => incompleteCommandId),
        Stream.changes,
        Stream.filter((commandId) => commandId !== null && commandId !== args.incompleteCommandId),
        Stream.map((commandId) => requestOpen(node, commandId)),
    );
    return Stream.unwrap(
        Effect.map(
            listenToPaletteKey(
                node,
                args.shortcut,
                Stream.map(changes, ({ shortcut }) => shortcut),
            ),
            (shortcutPresses) => Stream.mergeAll([shortcutPresses, offerChanges, formRequests], { concurrency: 'unbounded' }),
        ),
    );
});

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

// --- [PALETTE]

const Palette = decorate(
    Html.component({
        name: 'CommandPalette',
        props: Schema.Struct({ placement: Placement, open: Schema.optional(Schema.Boolean), shortcut: Schema.optional(CommandRegistry.HotkeySchema), keyBindings: Schema.Array(KeyBinding), ...Struct.Record(['recentLimit', 'limit'], Schema.Int) }),
        model: Schema.Struct({ open: Schema.Boolean, offers: Schema.NullOr(ReachableOffers), pages: Schema.NonEmptyArray(Page) }),
        message: Message,
        events: OpenEvent,
        reads: { registry: CommandRegistry, locale: { provider: LocaleKey, optional: true } },
        restore: false,
    }).make({
        init: () => ({ open: false, offers: null, pages: [ROOT_PAGE] }),
        update: ($, message) => {
            const { pages, offers } = $.model;
            const isInline = $.props.placement === 'inline';
            const isOpen = isInline || ($.props.open ?? $.model.open);
            const page = Array.lastNonEmpty(pages);
            const listing = buildListing($.reads.registry, offers ?? [], page, $.props, getTexts($.reads.locale));
            const { highlightedCommand, commands, pageCommand } = listing;
            const keepModel = () => $.set($.model);
            const focusField = HtmlCommand.Focus.make({ ref: FieldRef }).pipe(Command.asNoop);
            const toQueryMessage = (query: string, reachableOffers: typeof ReachableOffers.Type = offers ?? []) => CommandRegistry.Message.ChangedQuery({ offerIds: reachableOffers.map(({ offerId }) => offerId), query });
            const changePage = (change: Partial<typeof Page.Type>) => Array.modifyLastNonEmpty(pages, (current) => ({ ...current, ...change }));
            const showPages = (nextPages: Array.NonEmptyReadonlyArray<typeof Page.Type>) => {
                const { query } = Array.lastNonEmpty(nextPages);
                const next = $.evolve({ pages: nextPages }).run(focusField);
                return query === page.query ? next : next.send(CommandRegistry, toQueryMessage(query));
            };
            const openPage = (nextPage: Partial<typeof Page.Type>) => showPages(Array.append(changePage({ highlightedId: highlightedCommand?.id ?? null }), { ...ROOT_PAGE, ...nextPage }));
            const goBack = (depth = pages.length - 2) => showPages([Array.headNonEmpty(pages), ...Array.tailNonEmpty(pages).slice(0, depth)]);
            const changeQuery = (query: string) => {
                const next = $.evolve({ pages: changePage({ query, highlightedId: null, error: null }) });
                return page.kind === 'form' ? next : next.send(CommandRegistry, toQueryMessage(query));
            };
            const highlight = (index: number) => Option.match(Array.get(commands, index), { onNone: keepModel, onSome: ({ id }) => $.evolve({ pages: changePage({ highlightedId: id }) }).run(HtmlCommand.ScrollIntoView.make({ ref: OptionRef.at(id), options: { block: 'nearest' } }).pipe(Command.asNoop)) });
            const open = (reachableOffers: typeof ReachableOffers.Type, formCommandId: string | null) =>
                $.set({ open: true, offers: reachableOffers, pages: formCommandId === null ? [ROOT_PAGE] : [ROOT_PAGE, { ...ROOT_PAGE, id: formCommandId, kind: 'form' }] })
                    .send(CommandRegistry, toQueryMessage('', reachableOffers))
                    .emit(OpenEvent.ChangedOpen({ open: true }));
            const close = () => (isInline ? $.evolve({ pages: [ROOT_PAGE] }) : $.evolve({ open: false }).emit(OpenEvent.ChangedOpen({ open: false })));
            const escape = () => {
                const leavePage = () => (pages.length > 1 ? goBack() : close());
                return page.query === '' ? leavePage() : changeQuery('');
            };
            const toggleActions = () => {
                const commandWithActions = Option.filter(Option.fromUndefinedOr(highlightedCommand), ({ actions }) => actions.length > 0);
                const toggle = () => (page.kind === 'list' ? Option.match(commandWithActions, { onNone: close, onSome: ({ id }) => openPage({ id, kind: 'actions' }) }) : goBack());
                return isOpen ? toggle() : open(offers ?? [], null);
            };
            const run = ({ offerId, id, checked }: OfferedCommand, values: typeof FormValues.Type) => {
                const request = { offerId, commandId: id, values };
                const start = () => (checked === undefined ? close().run(Command.map(HtmlCommand.WaitForPaint.make({}), () => Message.PaintedClosed({ request }))) : $.send(CommandRegistry, CommandRegistry.Message.RequestedRun(request)));
                return isOpen ? start() : keepModel();
            };
            const showNextField = ({ id }: OfferedCommand, values: typeof FormValues.Type) => (page.kind === 'form' ? $.evolve({ pages: changePage({ values, query: '', error: null }) }) : openPage({ id, kind: 'form', values }));
            const submitValues = (command: OfferedCommand, values: typeof FormValues.Type) => ((command.form?.fields ?? []).every(({ name }) => Record.has(values, name)) ? run(command, values) : showNextField(command, values));
            const submitField = (command: OfferedCommand) => {
                const { name } = command.form?.fields.find((field) => !Record.has(page.values, field.name)) ?? { name: '' };
                return Option.match(command.form?.validate(name, page.query) ?? Option.none(), { onNone: () => submitValues(command, { ...page.values, [name]: page.query }), onSome: (error) => $.evolve({ pages: changePage({ error }) }) });
            };
            const select = (command: OfferedCommand, actionId?: string) => {
                const initialValues = listing.isFallback(command) ? Record.fromEntries((command.form?.fields ?? []).slice(0, 1).map(({ name }) => [name, page.query.trim()])) : {};
                return command.isMenu ? openPage({ id: command.id }) : UndefinedOr.match(findRunnable(command, actionId), { onUndefined: keepModel, onDefined: (runnable) => submitValues(runnable, initialValues) });
            };
            const selectHighlighted = () => {
                const submitPage = () => (page.kind === 'form' && pageCommand !== undefined ? submitField(pageCommand) : keepModel());
                return highlightedCommand === undefined ? submitPage() : select(highlightedCommand);
            };
            return Message.match(message, {
                RequestedOpen: ({ offers: reachableOffers, formCommandId }) => {
                    const openDialog = () => (isOpen && offers !== null ? keepModel() : open(offers ?? reachableOffers, formCommandId));
                    return isInline ? $.evolve({ offers: reachableOffers }).run(focusField) : openDialog();
                },
                ChangedOffers: ({ offers: reachableOffers }) => $.evolve({ offers: reachableOffers }),
                RequestedClose: close,
                FinishedClosing: () => (isOpen ? keepModel() : $.set({ open: false, offers: null, pages: [ROOT_PAGE] })),
                ChangedQuery: ({ query }) => changeQuery(query),
                PressedKey: ({ action, isRepeat }) =>
                    Match.value(action).pipe(
                        Match.when('select', selectHighlighted),
                        Match.when('actions', toggleActions),
                        Match.when('back', () => goBack()),
                        Match.when('escape', escape),
                        Match.orElse((navigation) => highlight(findTargetIndex(navigation, isRepeat, listing))),
                    ),
                PressedShortcut: ({ hotkey }) => {
                    const hasHotkey = ({ shortcut }: RegisteredCommand) => shortcut !== undefined && CommandRegistry.isSameHotkey(shortcut, hotkey);
                    const action = highlightedCommand?.actions.find(hasHotkey);
                    const selectListed = () => UndefinedOr.match(commands.find(hasHotkey), { onUndefined: keepModel, onDefined: (command) => select(command) });
                    return highlightedCommand === undefined || action === undefined ? selectListed() : select(highlightedCommand, action.id);
                },
                HighlightedOption: ({ id }) => $.evolve({ pages: changePage({ highlightedId: id }) }),
                ClickedOption: ({ id }) =>
                    Option.match(
                        Array.findFirst(commands, (command) => command.id === id),
                        { onNone: keepModel, onSome: (command) => select(command) },
                    ),
                ClickedBreadcrumb: ({ depth }) => goBack(depth),
                ClickedSelect: selectHighlighted,
                ClickedActions: toggleActions,
                PaintedClosed: ({ request }) => $.send(CommandRegistry, CommandRegistry.Message.RequestedRun(request)),
            });
        },
        parts: (p, { open, offers, pages }) => {
            const { keyBindings, placement, shortcut } = p.props;
            const { registry, locale } = p.reads;
            const isInline = placement === 'inline';
            const isDialogOpen = !isInline && (p.props.open ?? open) && offers !== null;
            const isOpen = isInline || isDialogOpen;
            const sharedTexts = LocaleProvider.text(locale);
            const texts = getTexts(locale);
            const page = Array.lastNonEmpty(pages);
            const buildList = (listPage: typeof Page.Type) => {
                const listing = buildListing(registry, offers ?? [], listPage, p.props, texts);
                return { ...listing, title: listing.pageCommand?.label ?? texts.commands, key: `${listPage.kind}:${listPage.id}`, kind: listPage.kind, isInert: listPage !== page, highlightedId: listing.highlightedCommand?.id };
            };
            const list = buildList(page);
            const lists = [...(page.kind === 'list' ? [] : pages.slice(-2, -1).map(buildList)), list];
            const { highlightedCommand, commands, hiddenCount, resultCount, isLoading, hasFailed, hasNoMatch, isLoadingFirstResults, pageCommand } = list;
            const field = page.kind === 'form' ? pageCommand?.form?.fields.find(({ name }) => !Record.has(page.values, name)) : undefined;
            const actions = page.kind === 'list' ? (highlightedCommand?.actions ?? []) : [];
            const defaultCommand = [field && pageCommand, highlightedCommand?.isMenu === true ? highlightedCommand : undefined, highlightedCommand && findRunnable(highlightedCommand)].find(Predicate.isNotUndefined);
            const { hotkeys, commandsById } = buildIndex(registry)(offers ?? []);
            const enabledHotkeys = isOpen ? [...actions, ...commands].flatMap((command) => Array.fromNullishOr(command.shortcut)) : [];
            const visibleShortcuts = Array.dedupeWith(
                commands.flatMap((command) => Array.fromNullishOr(command.shortcut).map((hotkey) => ({ id: command.id, hotkey }))),
                (left, right) => CommandRegistry.isSameHotkey(left.hotkey, right.hotkey),
            );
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
                    hasActions: actions.length > 0 || page.kind === 'actions',
                    kind: page.kind,
                    fieldTitle: field?.title,
                    statusText,
                    announcement: announcement.filter(Predicate.isNotUndefined).join(', '),
                    breadcrumbs: pages.slice(1, page.kind === 'list' ? undefined : -1).map(({ id }, depth) => ({ depth, title: commandsById.get(id)?.label ?? '' })),
                    hasVisibleShortcut: (id: string) => visibleShortcuts.some((visibleShortcut) => visibleShortcut.id === id),
                    trigger: p.part('span', (b) => b.attr('hidden', '').onMount(PaletteTrigger({ shortcut, isInline, isOpen: p.props.open === true, offerIds: registry.offers.map(({ id }) => id), incompleteCommandId: registry.incompleteCommandId }))),
                    frame: p.part('div', (b) => b.onMount(KeyScope({ scope, ...(!isInline && { active: isOpen, exclusive: true }) }))),
                    field: p.part('input', (b) =>
                        b
                            .ref(FieldRef)
                            .attrs({ type: 'text', autocomplete: 'off', autocorrect: 'off', autocapitalize: 'none', spellcheck: 'false', enterkeyhint: 'go' })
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
                            .onMount(FieldShortcuts({ bindings: keyBindings, hotkeys: hotkeys.filter((commandHotkey) => !keyBindings.some(({ hotkey }) => CommandRegistry.isSameHotkey(hotkey, commandHotkey))), enabledHotkeys, isNested: pages.length > 1, isOpen, scope })),
                    ),
                    breadcrumb: p.part('button', (b, depth: number) => b.attrs({ type: 'button' }).on('click', Message.ClickedBreadcrumb({ depth }))),
                    list: p.part('div', (b, commandList: (typeof lists)[number]) =>
                        b
                            .attrs({ id: getPartId(commandList, 'list'), role: 'listbox', 'aria-label': commandList.title, 'aria-busy': commandList.isLoading ? 'true' : undefined, inert: commandList.isInert ? '' : undefined })
                            .on('mousedown', () => undefined, { preventDefault: 'always' })
                            .onMount(Hover({ item: OPTION_ATTRIBUTE, current: commandList.highlightedId }).pipe(Mount.map(Option.match({ onNone: () => Component.noop, onSome: (id) => Message.HighlightedOption({ id }) })))),
                    ),
                    section: p.part('div', (b, commandList: (typeof lists)[number], index: number, hasLabel: boolean) => b.attrs({ role: hasLabel ? 'group' : 'presentation', 'aria-labelledby': hasLabel ? getPartId(commandList, 'section-label', `${index}`) : undefined })),
                    sectionLabel: p.part('div', (b, commandList: (typeof lists)[number], index: number) => b.attrs({ id: getPartId(commandList, 'section-label', `${index}`), 'aria-hidden': 'true' })),
                    option: p.part('div', (b, commandList: (typeof lists)[number], { id, checked, disabled, busy, tone, shortcut: commandShortcut, disabledReason, description }: RegisteredCommand) =>
                        b
                            .ref(OptionRef.at(id))
                            .attrs({
                                id: getPartId(commandList, 'option', id),
                                role: 'option',
                                [OPTION_ATTRIBUTE]: id,
                                'data-tone': tone,
                                'data-highlighted': commandList.highlightedId === id ? '' : undefined,
                                'aria-selected': `${commandList.highlightedId === id}`,
                                'aria-checked': checked === undefined ? undefined : `${checked}`,
                                'aria-disabled': disabled ? 'true' : undefined,
                                'aria-busy': busy ? 'true' : undefined,
                                'aria-keyshortcuts': commandShortcut === undefined ? undefined : (formatForAria(commandShortcut) ?? undefined),
                                'aria-describedby': (disabledReason ?? description) === undefined ? undefined : getPartId(commandList, 'description', id),
                            })
                            .on('click', Message.ClickedOption({ id })),
                    ),
                    description: p.part('span', (b, commandList: (typeof lists)[number], id: string) => b.attrs({ id: getPartId(commandList, 'description', id), 'aria-hidden': 'true' })),
                    status: p.part('p', (b) => b.attr('id', statusId)),
                    selectButton: p.part('button', (b) => b.attrs({ type: 'button', 'aria-disabled': defaultCommand === undefined ? 'true' : undefined }).on('click', Message.ClickedSelect())),
                    actionsButton: p.part('button', (b) => b.attrs({ type: 'button', 'aria-expanded': `${page.kind === 'actions'}` }).on('click', Message.ClickedActions())),
                }),
            });
        },
    }),
);

const CommandPalette = <Msg, R = never>(
    h: Html.H<Msg>,
    {
        placement = 'dialog',
        shortcut,
        placeholder,
        open,
        onOpen,
        leading,
        preview,
        recentLimit = 5,
        limit = 100,
        key = 'command-palette',
    }: {
        readonly placement?: typeof Placement.Type;
        readonly shortcut?: NonNullable<AppHotkeyBinding>;
        readonly placeholder?: string;
        readonly open?: boolean | undefined;
        readonly onOpen?: (open: boolean) => Msg;
        readonly leading?: (command: RegisteredCommand) => View.Content<Msg, R>;
        readonly preview?: (command: RegisteredCommand) => View.Content<Msg, R>;
        readonly recentLimit?: number;
        readonly limit?: number;
        readonly key?: string;
    } = {},
): View.Child<Msg, Component.Shared.Of<typeof CommandRegistry> | R> => {
    const keyBindings = Record.toEntries({ ...DEFAULT_KEYS, actions: [shortcut ?? ('Mod+K' as const)] }).flatMap(([action, hotkeys]) => hotkeys.map((hotkey) => ({ action, hotkey })));
    const drawShortcut = (action: typeof KeyAction.Type) =>
        keyBindings
            .filter((binding) => binding.action === action)
            .slice(0, 1)
            .map(({ hotkey }) => h.span.attr('aria-hidden', 'true').children(DisplayShortcut(h, { keys: hotkey })));
    return Palette(h, {
        key,
        props: { placement, open, shortcut, keyBindings, recentLimit, limit },
        onEmit: { ChangedOpen: (change) => onOpen?.(change.open) },
        view: (palette) => {
            const { dialog, texts, lists, highlightedCommand, defaultCommand, kind, breadcrumbs, fieldTitle, statusText } = palette;
            const fieldLabel = fieldTitle ?? placeholder;
            const drawOption = (list: (typeof lists)[number], command: (typeof lists)[number]['commands'][number]) => {
                const { id, label, disabledReason, description = disabledReason, parentLabel, shortcut: commandShortcut } = command;
                return palette
                    .option(decorate(h.div, 'item').key(id), list, command)
                    .children(
                        leading === undefined ? undefined : h.span.attrs({ class: 'part-leading', 'aria-hidden': 'true' }).children(leading(command)),
                        h.span
                            .class('part-text')
                            .children(
                                h.span.children(SearchMatcher.segments(label, list.getMatchRanges(command)).map(({ text, matched }, index) => (matched ? h.mark.key(`${index}`).children(text) : text))),
                                description === undefined ? undefined : palette.description(decorate(h.span, 'description'), list, id).children(disabledReason ?? description),
                            ),
                        parentLabel === undefined || parentLabel === list.pageCommand?.label ? undefined : decorate(h.span, 'description').attr('aria-hidden', 'true').children(parentLabel),
                        commandShortcut === undefined || !(palette.hasVisibleShortcut(id) || list.kind === 'actions') ? undefined : h.span.attrs({ class: 'part-trailing', 'aria-hidden': 'true' }).children(DisplayShortcut(h, { keys: commandShortcut })),
                    );
            };
            const frame = palette.frame(h.div).children(
                h.div.class('part-CommandPalette-header').children(
                    breadcrumbs.map(({ depth, title }) =>
                        palette
                            .breadcrumb(
                                decorate(h.button, 'button', { size: 'xs', variant: 'soft' })
                                    .key(`${depth}`)
                                    .attr('aria-label', texts.backTo({ page: title })),
                                depth,
                            )
                            .children(title),
                    ),
                    kind === 'list' ? undefined : decorate(h.span, 'badge').key('command').children(palette.title),
                    dialog.initialFocus(palette.field(h.input.key('field').attrs({ 'aria-label': fieldLabel ?? texts.search, placeholder: fieldLabel ?? texts.searchPlaceholder }))),
                ),
                h.div.attrs({ class: 'part-CommandPalette-progress', 'data-breathe': palette.isLoading ? '' : undefined, 'aria-hidden': 'true' }),
                h.div.class('part-CommandPalette-body').children(
                    lists
                        .filter(({ sections }) => sections.length > 0)
                        .map((list) =>
                            palette
                                .list(decorate(h.div, 'scroller').key(list.key).attrs({ 'data-kind': list.kind, 'data-presence': 'added' }), list)
                                .children(
                                    list.sections.map(({ title, commands }, index) =>
                                        palette.section(h.div.key(`${index}`), list, index, title !== undefined).children(title === undefined ? undefined : palette.sectionLabel(decorate(h.div, 'description'), list, index).children(title), ...commands.map((command) => drawOption(list, command))),
                                    ),
                                ),
                        ),
                    preview === undefined || highlightedCommand === undefined || kind !== 'list' ? undefined : h.aside.key('preview').attrs({ class: 'part-scroller part-CommandPalette-preview', 'aria-label': highlightedCommand.label }).children(preview(highlightedCommand)),
                ),
                statusText === undefined ? undefined : palette.status(decorate(h.p, 'description')).children(statusText),
                h.output.attr('data-visually-hidden', '').children(palette.announcement),
                h.div
                    .class('part-CommandPalette-footer')
                    .on('mousedown', () => undefined, { preventDefault: 'always' })
                    .children(
                        palette.selectButton(decorate(h.button, 'button', { size: 's', variant: 'ghost' })).children(defaultCommand?.label ?? highlightedCommand?.disabledReason ?? texts.noResults, ...drawShortcut('select')),
                        palette.hasActions ? palette.actionsButton(decorate(h.button, 'button', { size: 's', variant: 'ghost' })).children(texts.actions, ...drawShortcut('actions')) : undefined,
                    ),
            );
            return h.div.children(
                palette.trigger(h.span),
                palette.isInline
                    ? h.section.attrs({ class: 'part-CommandPalette-inline', 'aria-label': texts.commands }).children(frame)
                    : dialog.portal(h.div)?.children(dialog.backdrop(h.div.attr('data-presence', '')), dialog.viewport(h.div).children(dialog.popup(decorate(h.div, 'popup').attr('data-presence', '')).children(dialog.title(h.h2.attr('data-visually-hidden', '')).children(texts.commands), frame))),
            );
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { CommandPalette };
