import { isForeground } from '@rasm/web-interaction/focus/is-foreground';
import { KeyScope } from '@rasm/web-interaction/keyboard/scope';
import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { type AppHotkeyBinding, areHotkeysEqual, getHotkeyManager, resolveHotkeys } from '@tanstack/hotkeys';
import { Array, Effect, Function, MutableRef, Option, Order, Predicate, Record, Result, Schema, SchemaIssue, Stream, String, Struct, UndefinedOr } from 'effect';
import { AsyncResult, type AtomRegistry } from 'effect/reactivity';
import { type Component, Mount, UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { ActionButton } from '#/actions/button';
import type { ActionMenu } from '#/actions/menu';
import { Localized } from '#/localized';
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

interface CommandMenu<Msg, R> extends Omit<ActionMenu<Msg, R>, 'actions'>, Pick<ActionButton<Msg, R>, 'keywords' | 'shortcut'> {
    readonly result?: AsyncResult.AsyncResult<unknown, unknown> | undefined;
    readonly defaultAction?: string | undefined;
    readonly onQuery?: ((query: string) => Msg) | undefined;
    readonly actions: readonly (Command<Msg, R> | null)[];
}

type Command<Msg, R> = (ActionButton<Msg, R> & { readonly repeats?: boolean | undefined; readonly form?: CommandForm<Msg> | undefined; readonly actions?: undefined }) | CommandMenu<Msg, R>;

const HotkeySchema = Schema.declare((value): value is NonNullable<AppHotkeyBinding> => Predicate.isString(value) || Predicate.isObject(value) || Array.isArray(value));

const OfferedCommand = Schema.Struct({
    ...Struct.Record(['id', 'actionId', 'label', 'parentId'], Schema.String),
    ...Struct.Record(['description', 'disabledReason', 'group', 'tone', 'parentLabel', 'rowId', 'defaultActionId'], Schema.optional(Schema.String)),
    ...Struct.Record(['disabled', 'busy', 'hasFailed', 'repeats', 'isMenu', 'isChoice', 'handlesQuery', 'isQueryResult'], Schema.Boolean),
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

const getActionId = ({ id, label }: Pick<ActionButton<unknown>, 'id' | 'label'>): string => id ?? label;

const isSameHotkey = (left: AppHotkeyBinding, right: AppHotkeyBinding): boolean => {
    const alternatives = resolveHotkeys(right);
    return resolveHotkeys(left).some((hotkey) => alternatives.some((other) => areHotkeysEqual(hotkey, other)));
};

const collect = <Msg, R>(actions: readonly (Command<Msg, R> | null)[], parent?: typeof OfferedCommand.Type): readonly { readonly action: Command<Msg, R>; readonly command: typeof OfferedCommand.Type }[] =>
    actions.filter(Predicate.isNotNull).flatMap((action) => {
        const { group, disabled = false, result } = action;
        const button = action.actions === undefined ? action : undefined;
        const menu = action.actions === undefined ? undefined : action;
        const actionId = getActionId(action);
        const id = parent === undefined ? actionId : `${parent.id}/${actionId}`;
        const command = {
            id,
            actionId,
            ...Struct.pick(action, ['label', 'description', 'tone', 'keywords', 'shortcut']),
            group: Predicate.isObject(group) ? group.label : group,
            isChoice: Predicate.isObject(group),
            disabled: disabled !== false || parent?.disabled === true,
            disabledReason: Predicate.isString(disabled) ? disabled : parent?.disabledReason,
            busy: result?.waiting === true,
            hasFailed: result !== undefined && AsyncResult.isFailure(result),
            parentId: parent?.id ?? '',
            parentLabel: parent?.label,
            rowId: parent?.rowId ?? (parent?.isMenu === false ? parent.id : undefined),
            isQueryResult: parent?.handlesQuery === true,
            handlesQuery: menu?.onQuery !== undefined,
            defaultActionId: UndefinedOr.map(menu?.defaultAction, (chosen) => `${id}/${chosen}`),
            checked: button?.checked,
            repeats: button?.repeats ?? false,
            form: button?.form,
            isMenu: menu !== undefined && menu.defaultAction === undefined && menu.message === undefined && menu.href === undefined,
        };
        return [{ action, command }, ...collect(action.actions ?? [], command)];
    });

const indexActions = Function.memoize(<Msg, R>(actions: readonly Command<Msg, R>[]) => {
    const entries = collect(actions);
    const byId = new Map(entries.toReversed().map(({ command, action }) => [command.id, action] as const));
    const effects = new Map(entries.flatMap(({ command, action }) => (action.actions === undefined && action.effect !== undefined && action.hold === undefined ? [[command.id, action.effect] as const] : [])));
    return { commands: entries.map(Struct.get('command')), byId, effects };
});

const listShortcuts = Function.memoize((commands: readonly (typeof OfferedCommand.Type)[]) => commands.filter(({ rowId }) => rowId === undefined).flatMap(({ id, defaultActionId = id, shortcut, repeats }) => Array.fromNullishOr(shortcut).map((hotkey) => ({ commandId: defaultActionId, hotkey, repeats }))));

const isEnabled = ({ disabled, busy, isMenu }: typeof OfferedCommand.Type, row: typeof OfferedCommand.Type | undefined): boolean => !disabled && (isMenu || !busy) && row?.busy !== true;

const nextField = (form: CommandForm<unknown> | undefined, values: typeof Run.fields.values.Type) => form?.fields.find(({ name }) => !Record.has(values, name));

const getMessage = <Msg, R>(action: Command<Msg, R>, { values, query }: typeof Run.Type): Msg | undefined =>
    action.actions === undefined ? (action.hold?.instead ?? action.message ?? UndefinedOr.map(action.form, ({ toMessage }) => Option.getOrUndefined(toMessage(values)))) : UndefinedOr.match(query, { onUndefined: () => action.message, onDefined: (text) => action.onQuery?.(text) });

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
    const latest = MutableRef.make(args);
    const getKeys = ({ bindings }: typeof args) => {
        const scope = KeyScope.of(node);
        return Record.fromEntries(bindings.map(({ commandId, hotkey, repeats }) => [commandId, { hotkey, scope, options: { conflictBehavior: 'allow' as const, requireReset: !repeats } }]));
    };
    const isBoundByEarlierOffer = (commandId: string) => {
        const scope = KeyScope.of(node);
        const precedesNode = (offer: Element) => KeyScope.of(offer) === scope && isReachable(offer) && (offer.compareDocumentPosition(node) & Node.DOCUMENT_POSITION_FOLLOWING) !== 0;
        return MutableRef.get(latest).bindings.some((binding) => binding.commandId === commandId && binding.competingOfferIds.some((offerId) => Array.fromNullishOr(getTreeRoot(node).getElementById(offerId)).some(precedesNode)));
    };
    const keyChanges = changes.pipe(
        Stream.map((next) => getKeys(MutableRef.setAndGet(latest, next))),
        Stream.changes,
    );
    return Shortcuts.stream(getKeys(args), { target: node.ownerDocument, accepts: (commandId) => isReachable(node) && !isBoundByEarlierOffer(commandId) }, keyChanges).pipe(Stream.map(({ id }) => ({ offerId: node.id, commandId: id })));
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
            const offers = new Map($.collected.map((offer) => [offer.id, offer.commands] as const));
            const candidate = Array.findFirst(offerIds, (offerId) =>
                Option.gen(function* () {
                    const commands = yield* Option.fromUndefinedOr(offers.get(offerId));
                    const command = yield* Array.findFirst(commands, ({ id }) => id === commandId);
                    return { offerId, command, row: commands.find(({ id }) => id === command.rowId) };
                }),
            );
            return Option.match(
                Option.filter(candidate, ({ command, row }) => isEnabled(command, row)),
                {
                    onNone: () => $.set($.model),
                    onSome: ({ offerId, command: { isMenu, form, rowId = commandId, isQueryResult }, row }) => {
                        const recent = recentCommands.set((recentIds) => Array.take(Array.dedupe([rowId, ...recentIds]), MAX_RECENT_COMMANDS));
                        return isMenu || nextField(form, values) !== undefined
                            ? $.evolve({ incompleteCommandId: commandId })
                            : $.evolve({ runs: [...runs.filter((run) => offers.has(run.offerId)), { runId: nextRunId, offerId, commandId, values }], nextRunId: nextRunId + 1, incompleteCommandId: null }).run(...(isQueryResult || row?.isQueryResult === true ? [] : [recent]));
                    },
                },
            );
        },
        ChangedQuery: ($, { offerIds, commandId, query }) => {
            const { runs, nextRunId } = $.model;
            const queryRuns = $.collected.filter(({ id }) => offerIds.includes(id)).flatMap((offer) => offer.commands.filter(({ id, rowId, handlesQuery }) => handlesQuery && (commandId === '' ? rowId === undefined : id === commandId)).map((command) => ({ offerId: offer.id, commandId: command.id, values: {}, query })));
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
    reads: { registry: { provider: Registry, report: (_model, { commands }: { readonly commands: readonly (typeof OfferedCommand.Type)[] }, id) => ({ id: id('offer'), commands }) }, ...Localized.reads },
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
    nextField,
    makeForm: <Values, Msg>(schema: Schema.Codec<Values, unknown> & { readonly fields: Record.ReadonlyRecord<string, Schema.Codec<unknown, unknown>> }, toMessage: (values: Values) => Msg): CommandForm<Msg> => {
        const formatIssue = SchemaIssue.makeFormatterStandardSchemaV1();
        const decodeValues = Schema.decodeUnknownOption(Schema.toCodecStringTree(schema));
        const fieldDecoders = Record.map(schema.fields, (field) => Schema.decodeUnknownResult(Schema.toCodecStringTree(field)));
        return {
            fields: Record.collect(schema.fields, (name, field) => ({ name, title: Schema.resolveAnnotations(field)?.title ?? String.capitalize(name) })),
            validate: (name, text) =>
                Record.get(fieldDecoders, name).pipe(
                    Option.flatMap((decode) => Result.getFailure(decode(text))),
                    Option.flatMap(({ issue }) => Array.head(formatIssue(issue).issues)),
                    Option.map(Struct.get('message')),
                ),
            toMessage: (values) => Option.map(decodeValues(values), toMessage),
        };
    },
    offer: <Msg, R = never>(h: Html.H<Msg>, actions: readonly Command<Msg, R>[], { key = 'commands' }: { readonly key?: string } = {}): View.Child<Msg, R | Component.Shared.Of<typeof Registry> | AtomRegistry.AtomRegistry> => {
        const { commands, effects, byId } = indexActions(actions);
        return Offer(h, {
            key,
            props: { commands, effects },
            onEmit: { Ran: (run) => UndefinedOr.map(byId.get(run.commandId), (action) => getMessage(action, run)) },
            view: ({ runs, run: trigger, marker }) =>
                marker(h.span).children(
                    runs.map((run) => {
                        const action = byId.get(run.commandId);
                        const part = action?.actions === undefined ? action?.part : undefined;
                        return trigger(h.span.key(`${run.runId}`), run, UndefinedOr.map(action, getActionId)).children(action?.href === undefined ? part?.(h.button) : h.a.attr('href', action.href));
                    }),
                ),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CommandRegistry };
