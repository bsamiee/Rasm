import { isForeground } from '@rasm/web-interaction/focus/is-foreground';
import { KeyScope } from '@rasm/web-interaction/keyboard/scope';
import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { type AppHotkeyBinding, areHotkeysEqual, getHotkeyManager, resolveHotkeys } from '@tanstack/hotkeys';
import { Array, Effect, Equal, Function, MutableRef, Option, Order, Predicate, Record, Result, Schema, SchemaIssue, Stream, String, Struct, UndefinedOr } from 'effect';
import { AsyncResult, type AtomRegistry } from 'effect/reactivity';
import { type Component, Mount, UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { ActionButton } from '#/actions/button';
import type { ActionMenu } from '#/actions/menu';
import { LocaleProvider } from '#/localization';
import { Preference } from '#/preference';

// --- [VALUES] --------------------------------------------------------------------------

const OFFER_ATTRIBUTE = 'data-command-offer';

const MAX_RECENT_COMMANDS = 20;

const recentCommands = Preference.of('RecentCommands', { schema: Schema.Array(Schema.String), initial: [] });

// --- [TYPES] ---------------------------------------------------------------------------

interface CommandForm<out Msg> {
    readonly fields: readonly { readonly name: string; readonly title: string }[];
    readonly validate: (name: string, text: string) => Option.Option<string>;
    readonly toMessage: (values: Record.ReadonlyRecord<string, string>) => Option.Option<Msg>;
}

interface ActionProperties extends Pick<ActionButton<unknown, unknown>, 'id' | 'label' | 'description' | 'group' | 'tone' | 'keywords' | 'shortcut' | 'disabled' | 'checked' | 'effect' | 'hold'> {
    readonly result?: AsyncResult.AsyncResult<unknown, unknown> | undefined;
    readonly repeats?: boolean | undefined;
    readonly form?: CommandForm<unknown> | undefined;
    readonly defaultAction?: string | undefined;
    readonly onQuery?: ((query: string) => unknown) | undefined;
    readonly message?: unknown;
    readonly href?: string | undefined;
    readonly actions?: readonly (ActionProperties | null)[] | undefined;
}

type CommandButton<Msg, R> = ActionButton<Msg, R> & { readonly repeats?: boolean | undefined; readonly form?: CommandForm<Msg> | undefined; readonly actions?: undefined };

interface CommandMenu<Msg, R> extends Omit<ActionMenu<Msg, R>, 'actions'>, Pick<ActionProperties, 'keywords' | 'shortcut' | 'result' | 'defaultAction'> {
    readonly onQuery?: ((query: string) => Msg) | undefined;
    readonly actions: readonly (Command<Msg, R> | null)[];
}

type Command<Msg, R> = CommandButton<Msg, R> | CommandMenu<Msg, R>;

const HotkeySchema = Schema.declare((value): value is NonNullable<AppHotkeyBinding> => Predicate.isString(value) || Predicate.isObject(value) || Array.isArray(value));

const OfferedCommand = Schema.Struct({
    ...Struct.Record(['id', 'label', 'parentId'], Schema.String),
    ...Struct.Record(['description', 'disabledReason', 'group', 'tone', 'parentLabel', 'rowId', 'defaultActionId'], Schema.optional(Schema.String)),
    ...Struct.Record(['disabled', 'busy', 'hasFailed', 'repeats', 'isMenu', 'handlesQuery', 'isQueryResult'], Schema.Boolean),
    checked: Schema.optional(Schema.Boolean),
    keywords: Schema.optional(Schema.Array(Schema.String)),
    shortcut: Schema.optional(HotkeySchema),
    form: Schema.optional(Schema.declare((value): value is CommandForm<unknown> => Predicate.hasProperty(value, 'validate'))),
});

const Run = Schema.Struct({ runId: Schema.Int, offerId: Schema.String, commandId: Schema.String, values: Schema.Record(Schema.String, Schema.String), query: Schema.optional(Schema.String) });

const KeyBinding = Schema.Struct({ commandId: Schema.String, hotkey: HotkeySchema, repeats: Schema.Boolean, competingOfferIds: Schema.Array(Schema.String) });

const Message = UiSchema.TaggedEnum({ RequestedRun: { offerIds: Schema.Array(Schema.String), ...Struct.pick(Run.fields, ['commandId', 'values']) }, ChangedQuery: { offerIds: Schema.Array(Schema.String), commandId: Schema.String, query: Schema.String }, CompletedRun: { runId: Schema.Int } });

const OfferMessage = UiSchema.TaggedEnum({ PressedShortcut: { offerId: Schema.String, commandId: Schema.String }, MountedRun: { run: Run, actionId: Schema.String } });

const OfferEvent = UiSchema.TaggedEnum({ Ran: Run.fields });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COMMANDS]

const getActionId = ({ id, label }: Pick<ActionProperties, 'id' | 'label'>): string => id ?? label;

const isSameHotkey = (left: AppHotkeyBinding, right: AppHotkeyBinding): boolean => resolveHotkeys(left).some((hotkey) => resolveHotkeys(right).some((other) => areHotkeysEqual(hotkey, other)));

const toCommands = (actions: readonly (ActionProperties | null)[], parent: typeof OfferedCommand.Type | undefined): readonly (typeof OfferedCommand.Type)[] =>
    actions.filter(Predicate.isNotNull).flatMap((action) => {
        const { label, description, group, tone, keywords, shortcut, disabled = false, result, checked, repeats = false, form, defaultAction, onQuery } = action;
        const id = `${parent === undefined ? '' : `${parent.id}/`}${getActionId(action)}`;
        const command = {
            id,
            label,
            description,
            group: Predicate.isObject(group) ? group.label : group,
            tone,
            keywords,
            shortcut,
            disabled: disabled !== false || parent?.disabled === true,
            disabledReason: Predicate.isString(disabled) ? disabled : parent?.disabledReason,
            busy: result?.waiting === true,
            hasFailed: result !== undefined && AsyncResult.isFailure(result),
            parentId: parent?.id ?? '',
            parentLabel: parent?.label,
            rowId: parent?.rowId ?? (parent?.isMenu === false ? parent.id : undefined),
            isQueryResult: parent?.handlesQuery === true,
            handlesQuery: onQuery !== undefined,
            defaultActionId: UndefinedOr.map(defaultAction, (actionId) => `${id}/${actionId}`),
            checked,
            repeats,
            form,
            isMenu: action.actions !== undefined && [defaultAction, action.message, action.href].every(Predicate.isUndefined),
        };
        return [command, ...toCommands(action.actions ?? [], command)];
    });

const listCommands = Function.memoize((actions: readonly ActionProperties[]) => toCommands(actions, undefined));

const listShortcuts = Function.memoize((commands: readonly (typeof OfferedCommand.Type)[]) => commands.filter(({ rowId }) => rowId === undefined).flatMap(({ id, defaultActionId = id, shortcut, repeats }) => Array.fromNullishOr(shortcut).map((hotkey) => ({ commandId: defaultActionId, hotkey, repeats }))));

const toEffects = (actions: readonly (ActionProperties | null)[], prefix: string): readonly (readonly [string, NonNullable<ActionProperties['effect']>])[] =>
    actions.filter(Predicate.isNotNull).flatMap((action) => {
        const id = `${prefix}${getActionId(action)}`;
        return [...(action.effect === undefined || action.hold !== undefined ? [] : [[id, action.effect] as const]), ...toEffects(action.actions ?? [], `${id}/`)];
    });

const listEffects = Function.memoize((actions: readonly ActionProperties[]) => new Map(toEffects(actions, '')));

const isEnabled = ({ disabled, busy, isMenu }: typeof OfferedCommand.Type, row: typeof OfferedCommand.Type | undefined): boolean => !disabled && (isMenu || !busy) && row?.busy !== true;

const isMenuAction = <Msg, R>(action: Command<Msg, R>): action is CommandMenu<Msg, R> => action.actions !== undefined;

const getMessage = <Msg, R>(action: Command<Msg, R>, { values, query }: Pick<typeof Run.Type, 'values' | 'query'>): Msg | undefined => {
    const getButtonMessage = ({ hold, message, form }: CommandButton<Msg, R>) => hold?.instead ?? message ?? Option.getOrUndefined(Option.flatMap(Option.fromUndefinedOr(form), ({ toMessage }) => toMessage(values)));
    const getMenuMessage = ({ message, onQuery }: CommandMenu<Msg, R>) => (query === undefined ? message : onQuery?.(query));
    return isMenuAction(action) ? getMenuMessage(action) : getButtonMessage(action);
};

const findAction = <Msg, R>(actions: readonly (Command<Msg, R> | null)[], id: string): Command<Msg, R> | undefined =>
    actions
        .filter(Predicate.isNotNull)
        .filter((action) => id === getActionId(action) || id.startsWith(`${getActionId(action)}/`))
        .map((action) => (id === getActionId(action) ? action : findAction(action.actions ?? [], id.slice(getActionId(action).length + 1))))
        .find(Predicate.isNotUndefined);

// --- [REACH]

const getTreeRoot = (node: Element): Document | ShadowRoot => {
    const root = node.getRootNode();
    return root instanceof ShadowRoot ? root : node.ownerDocument;
};

const isReachable = ({ parentElement }: Element): boolean => parentElement !== null && isForeground(parentElement);

const findReachableOffers = (node: Element) => {
    const manager = getHotkeyManager();
    const { active } = manager.scopes.state;
    const offers = Array.fromIterable(getTreeRoot(node).querySelectorAll(`[${OFFER_ATTRIBUTE}]`)).map((element) => ({ element, scope: KeyScope.of(element) }));
    return Array.sortWith(
        offers.filter(({ element, scope }) => manager.isScopeActive(scope) && isReachable(element)),
        ({ scope }) => active.indexOf(scope),
        Order.flip(Order.Number),
    ).map(({ element, scope }) => ({ offerId: element.id, isScoped: scope !== 'global' }));
};

const CommandShortcuts = Mount.makeStream('CommandShortcuts', { args: { bindings: Schema.Array(KeyBinding) } }, (node: HTMLElement, args, changes) => {
    const latestBindings = MutableRef.make(args.bindings);
    const getKeys = () => {
        const scope = KeyScope.of(node);
        return Record.fromEntries(MutableRef.get(latestBindings).map(({ commandId, hotkey, repeats }) => [commandId, { hotkey, scope, options: { conflictBehavior: 'allow' as const, requireReset: !repeats } }]));
    };
    const isBoundByEarlierOffer = (commandId: string) => {
        const scope = KeyScope.of(node);
        const precedesNode = (offer: Element) => KeyScope.of(offer) === scope && isReachable(offer) && (offer.compareDocumentPosition(node) & Node.DOCUMENT_POSITION_FOLLOWING) !== 0;
        return MutableRef.get(latestBindings).some((binding) => binding.commandId === commandId && binding.competingOfferIds.some((offerId) => Array.fromNullishOr(getTreeRoot(node).getElementById(offerId)).some(precedesNode)));
    };
    const keyChanges = changes.pipe(
        Stream.map(({ bindings }) => {
            MutableRef.set(latestBindings, bindings);
            return getKeys();
        }),
        Stream.changesWith((left, right) => Equal.equals(left, right)),
    );
    return Shortcuts.stream(getKeys(), { target: node.ownerDocument, accepts: (commandId) => isReachable(node) && !isBoundByEarlierOffer(commandId) }, keyChanges).pipe(Stream.map(({ id }) => ({ offerId: node.id, commandId: id })));
});

const ClickFirstChild = Mount.make('ClickFirstChild', {}, (node: HTMLElement) => Effect.sync(() => node.querySelector<HTMLElement>(':scope > *')?.click()));

// --- [REGISTRY]

const Registry = Html.component({
    name: 'CommandRegistry',
    model: Schema.Struct({ runs: Schema.Array(Run), nextRunId: Schema.Int, incompleteCommandId: Schema.NullOr(Schema.String) }),
    message: Message,
    reads: { recentIds: recentCommands },
    shares: {
        value: ({ model: { runs, incompleteCommandId }, reads: { recentIds }, collected }) => ({ runs, recentIds, incompleteCommandId, offers: collected }),
        receives: ['RequestedRun', 'ChangedQuery', 'CompletedRun'],
        collects: { schema: Schema.Struct({ id: Schema.String, commands: Schema.Array(OfferedCommand) }) },
    },
    restore: false,
}).make({
    init: () => ({ runs: [], nextRunId: 0, incompleteCommandId: null }),
    update: {
        RequestedRun: ($, { offerIds, commandId, values }) => {
            const { runs, nextRunId } = $.model;
            const offers = offerIds.flatMap((offerId) => $.collected.filter(({ id }) => id === offerId));
            const candidates = offers.flatMap(({ id: offerId, commands }) => commands.filter(({ id }) => id === commandId).map((command) => ({ offerId, command, row: commands.find(({ id }) => id === command.rowId) })));
            const activeRuns = runs.filter((run) => $.collected.some(({ id }) => id === run.offerId));
            const start = (offerId: string, rowId: string) => $.evolve({ runs: [...activeRuns, { runId: nextRunId, offerId, commandId, values }], nextRunId: nextRunId + 1, incompleteCommandId: null }).run(recentCommands.set((recentIds) => Array.take(Array.dedupe([rowId, ...recentIds]), MAX_RECENT_COMMANDS)));
            return Option.match(
                Option.filter(Array.head(candidates), ({ command, row }) => isEnabled(command, row)),
                { onNone: () => $.set($.model), onSome: ({ offerId, command: { isMenu, form, rowId = commandId } }) => (isMenu || form?.fields.some(({ name }) => !Record.has(values, name)) === true ? $.evolve({ incompleteCommandId: commandId }) : start(offerId, rowId)) },
            );
        },
        ChangedQuery: ($, { offerIds, commandId, query }) => {
            const { runs, nextRunId } = $.model;
            const queryRuns = $.collected.filter(({ id }) => offerIds.includes(id)).flatMap((offer) => offer.commands.filter(({ id, rowId, handlesQuery }) => handlesQuery && (rowId === undefined || id === commandId)).map((command) => ({ offerId: offer.id, commandId: command.id, values: {}, query })));
            return $.evolve({ runs: [...runs, ...queryRuns.map((run, index) => ({ ...run, runId: nextRunId + index }))], nextRunId: nextRunId + queryRuns.length, incompleteCommandId: null });
        },
        CompletedRun: ($, { runId }) => $.evolve({ runs: $.model.runs.filter((run) => run.runId !== runId) }),
    },
    parts: () => ({}),
});

const Offer = Html.component({
    name: 'CommandOffer',
    props: Schema.Struct({ commands: Schema.Array(OfferedCommand), effects: ActionButton.EffectsById }),
    model: Schema.Null,
    message: OfferMessage,
    events: OfferEvent,
    reads: { registry: { provider: Registry, report: (_model, { commands }: { readonly commands: readonly (typeof OfferedCommand.Type)[] }, id) => ({ id: id('offer'), commands }) }, locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: () => null,
    update: {
        PressedShortcut: ($, { offerId, commandId }) => $.send(Registry, Message.RequestedRun({ offerIds: [offerId], commandId, values: {} })),
        MountedRun: ($, { run, actionId }) =>
            $.emit(OfferEvent.Ran(run))
                .send(Registry, Message.CompletedRun({ runId: run.runId }))
                .run(...Array.fromNullishOr($.props.effects.get(run.commandId)).map((effect) => ActionButton.start(actionId, effect, $.reads.locale))),
    },
    parts: (p) => {
        const offerId = p.id('offer');
        const { runs, offers } = p.reads.registry;
        const bindings = Array.dedupeWith(listShortcuts(p.props.commands), (left, right) => isSameHotkey(left.hotkey, right.hotkey));
        const findCompetingOffers = (hotkey: AppHotkeyBinding) => offers.filter(({ id, commands }) => id !== offerId && listShortcuts(commands).some((other) => isSameHotkey(other.hotkey, hotkey))).map(({ id }) => id);
        return {
            runs: runs.filter((run) => run.offerId === offerId),
            marker: p.part('span', (b) => b.attrs({ id: offerId, hidden: '', [OFFER_ATTRIBUTE]: '' }).onMount(CommandShortcuts({ bindings: bindings.map((binding) => ({ ...binding, competingOfferIds: findCompetingOffers(binding.hotkey) })) }).pipe(Mount.map(OfferMessage.PressedShortcut)))),
            run: p.part('span', (b, run: typeof Run.Type, actionId: string = run.commandId) => b.onMount(ClickFirstChild().pipe(Mount.map(() => OfferMessage.MountedRun({ run, actionId }))))),
        };
    },
});

const CommandRegistry = Object.assign(Registry, {
    HotkeySchema,
    Message,
    findReachableOffers,
    isEnabled,
    isSameHotkey,
    makeForm: <Values, Msg>(schema: Schema.Codec<Values, unknown> & { readonly fields: Record.ReadonlyRecord<string, Schema.Codec<unknown, unknown>> }, toMessage: (values: Values) => Msg): CommandForm<Msg> => {
        const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();
        const decodeValues = Schema.decodeUnknownOption(Schema.toCodecStringTree(schema));
        const fieldDecoders = Record.map(schema.fields, (field) => Schema.decodeUnknownResult(Schema.toCodecStringTree(field)));
        return {
            fields: Record.toEntries(schema.fields).map(([name, field]) => ({ name, title: Schema.resolveAnnotations(field)?.title ?? String.capitalize(name) })),
            validate: (name, text) =>
                Record.get(fieldDecoders, name).pipe(
                    Option.flatMap((decode) => Result.getFailure(decode(text))),
                    Option.flatMap(({ issue }) => Array.head(formatIssue(issue).issues)),
                    Option.map(Struct.get('message')),
                ),
            toMessage: (values) => Option.map(decodeValues(values), toMessage),
        };
    },
    offer: <Msg, R = never>(h: Html.H<Msg>, actions: readonly Command<Msg, R>[], { key = 'commands' }: { readonly key?: string } = {}): View.Child<Msg, R | Component.Shared.Of<typeof Registry> | AtomRegistry.AtomRegistry> =>
        Offer(h, {
            key,
            props: { commands: listCommands(actions), effects: listEffects(actions) },
            onEmit: { Ran: (run) => UndefinedOr.map(findAction(actions, run.commandId), (action) => getMessage(action, run)) },
            view: ({ runs, run: trigger, marker }) =>
                marker(h.span).children(
                    runs.map((run) => {
                        const action = findAction(actions, run.commandId);
                        const part = action === undefined || isMenuAction(action) ? undefined : action.part;
                        return trigger(h.span.key(`${run.runId}`), run, UndefinedOr.map(action, getActionId)).children(action?.href === undefined ? part?.(h.button) : h.a.attr('href', action.href));
                    }),
                ),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CommandRegistry };
