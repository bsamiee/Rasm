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

const CommandProperties = Schema.Struct({
    ...Struct.Record(['id', 'label', 'parentId'], Schema.String),
    ...Struct.Record(['description', 'disabledReason', 'group', 'tone', 'parentLabel', 'defaultActionId'], Schema.optional(Schema.String)),
    ...Struct.Record(['disabled', 'busy', 'hasFailed', 'repeats', 'isMenu', 'handlesQuery', 'isQueryResult'], Schema.Boolean),
    checked: Schema.optional(Schema.Boolean),
    keywords: Schema.optional(Schema.Array(Schema.String)),
    shortcut: Schema.optional(HotkeySchema),
    form: Schema.optional(Schema.declare((value): value is CommandForm<unknown> => Predicate.hasProperty(value, 'validate'))),
});

interface RegisteredCommand extends Schema.Schema.Type<typeof CommandProperties> {
    readonly actions: readonly RegisteredCommand[];
}

const RegisteredCommand: Schema.Codec<RegisteredCommand> = Schema.Struct({ ...CommandProperties.fields, actions: Schema.Array(Schema.suspend((): Schema.Codec<RegisteredCommand> => RegisteredCommand)) });

const Run = Schema.Struct({ runId: Schema.Int, offerId: Schema.String, commandId: Schema.String, values: Schema.Record(Schema.String, Schema.String), query: Schema.optional(Schema.String) });

const KeyBinding = Schema.Struct({ commandId: Schema.String, hotkey: HotkeySchema, repeats: Schema.Boolean, competingOfferIds: Schema.Array(Schema.String) });

const Message = UiSchema.TaggedEnum({ RequestedRun: Struct.pick(Run.fields, ['offerId', 'commandId', 'values']), ChangedQuery: { offerIds: Schema.Array(Schema.String), query: Schema.String }, CompletedRun: { runId: Schema.Int } });

const OfferMessage = UiSchema.TaggedEnum({ PressedShortcut: { offerId: Schema.String, commandId: Schema.String }, MountedRun: { run: Run, actionId: Schema.String } });

const OfferEvent = UiSchema.TaggedEnum({ Ran: Run.fields });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COMMANDS]

const getActionId = ({ id, label }: Pick<ActionProperties, 'id' | 'label'>): string => id ?? label;

const isSameHotkey = (left: AppHotkeyBinding, right: AppHotkeyBinding): boolean => resolveHotkeys(left).some((hotkey) => resolveHotkeys(right).some((other) => areHotkeysEqual(hotkey, other)));

const toCommands = (actions: readonly ActionProperties[], parent: Pick<RegisteredCommand, 'id' | 'label' | 'handlesQuery'> | undefined): readonly RegisteredCommand[] =>
    actions.flatMap((action) => {
        const { label, description, group, tone, keywords, shortcut, disabled = false, result, checked, repeats = false, form, defaultAction, onQuery } = action;
        const prefix = parent === undefined ? '' : `${parent.id}/`;
        const id = `${prefix}${getActionId(action)}`;
        const isMenu = action.actions !== undefined && [defaultAction, action.message, action.href].every(Predicate.isUndefined);
        const command = {
            id,
            label,
            description,
            group: Predicate.isObject(group) ? group.label : group,
            tone,
            keywords,
            shortcut,
            disabled: disabled !== false,
            disabledReason: Predicate.isString(disabled) ? disabled : undefined,
            busy: result?.waiting === true,
            hasFailed: result !== undefined && AsyncResult.isFailure(result),
            parentId: parent?.id ?? '',
            parentLabel: parent?.label,
            isQueryResult: parent?.handlesQuery === true,
            handlesQuery: onQuery !== undefined,
            defaultActionId: UndefinedOr.map(defaultAction, (actionId) => `${id}/${actionId}`),
            checked,
            repeats,
            form,
            isMenu,
        };
        const children = toCommands((action.actions ?? []).filter(Predicate.isNotNull), command);
        return isMenu ? [{ ...command, actions: [] }, ...children] : [{ ...command, actions: children.filter((child) => !child.isMenu) }];
    });

const listCommands = Function.memoize((actions: readonly ActionProperties[]) => toCommands(actions, undefined));

const toEffects = (actions: readonly (ActionProperties | null)[], prefix: string): readonly (readonly [string, NonNullable<ActionProperties['effect']>])[] =>
    actions.filter(Predicate.isNotNull).flatMap((action) => {
        const id = `${prefix}${getActionId(action)}`;
        return [...(action.effect === undefined || action.hold !== undefined ? [] : [[id, action.effect] as const]), ...toEffects(action.actions ?? [], `${id}/`)];
    });

const listEffects = Function.memoize((actions: readonly ActionProperties[]) => new Map(toEffects(actions, '')));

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
    return changes.pipe(
        Stream.tap(({ bindings }) =>
            Effect.andThen(
                Effect.yieldNow,
                Effect.sync(() => MutableRef.set(latestBindings, bindings)),
            ),
        ),
        Stream.map(({ bindings }) => bindings.map(Struct.omit(['competingOfferIds']))),
        Stream.changesWith((left, right) => Equal.equals(left, right)),
        Stream.switchMap((bindings) => {
            const scope = KeyScope.of(node);
            const precedesNode = (offer: Element) => KeyScope.of(offer) === scope && isReachable(offer) && (offer.compareDocumentPosition(node) & Node.DOCUMENT_POSITION_FOLLOWING) !== 0;
            const isBoundByEarlierOffer = (commandId: string) => MutableRef.get(latestBindings).some((binding) => binding.commandId === commandId && binding.competingOfferIds.some((offerId) => Array.fromNullishOr(getTreeRoot(node).getElementById(offerId)).some(precedesNode)));
            return Shortcuts.stream(Record.fromEntries(bindings.map(({ commandId, hotkey, repeats }) => [commandId, { hotkey, scope, options: { conflictBehavior: 'allow' as const, requireReset: !repeats } }])), { accepts: (commandId) => isReachable(node) && !isBoundByEarlierOffer(commandId) }).pipe(
                Stream.map(({ id }) => ({ offerId: node.id, commandId: id })),
            );
        }),
    );
});

const ClickFirstChild = Mount.make('ClickFirstChild', {}, (node: HTMLElement) =>
    Effect.sync(() => {
        const { firstElementChild } = node;
        (firstElementChild instanceof HTMLElement ? firstElementChild : undefined)?.click();
    }),
);

// --- [REGISTRY]

const Registry = Html.component({
    name: 'CommandRegistry',
    model: Schema.Struct({ runs: Schema.Array(Run), nextRunId: Schema.Int, incompleteCommandId: Schema.NullOr(Schema.String) }),
    message: Message,
    reads: { recentIds: recentCommands },
    shares: {
        value: ({ model: { runs, incompleteCommandId }, reads: { recentIds }, collected }) => ({ runs, recentIds, incompleteCommandId, offers: collected }),
        receives: ['RequestedRun', 'ChangedQuery', 'CompletedRun'],
        collects: { schema: Schema.Struct({ id: Schema.String, commands: Schema.Array(RegisteredCommand) }) },
    },
    restore: false,
}).make({
    init: () => ({ runs: [], nextRunId: 0, incompleteCommandId: null }),
    update: {
        RequestedRun: ($, { offerId, commandId, values }) => {
            const { runs, nextRunId } = $.model;
            const commands = $.collected.filter(({ id }) => id === offerId).flatMap((offer) => offer.commands);
            const parent = commands.find(({ actions }) => actions.some(({ id }) => id === commandId));
            const command = commands.find(({ id }) => id === commandId) ?? parent?.actions.find(({ id }) => id === commandId);
            const isUnavailable = command === undefined || [command, parent].some((entry) => entry?.disabled === true || entry?.busy === true);
            const isIncomplete = command?.form?.fields.some(({ name }) => !Record.has(values, name)) === true;
            const activeRuns = runs.filter((run) => $.collected.some(({ id }) => id === run.offerId));
            const start = () => $.evolve({ runs: [...activeRuns, { runId: nextRunId, offerId, commandId, values }], nextRunId: nextRunId + 1, incompleteCommandId: null }).run(recentCommands.set((recentIds) => Array.take(Array.dedupe([parent?.id ?? commandId, ...recentIds]), MAX_RECENT_COMMANDS)));
            const startOrAsk = () => (isIncomplete ? $.evolve({ incompleteCommandId: commandId }) : start());
            return isUnavailable ? $.set($.model) : startOrAsk();
        },
        ChangedQuery: ($, { offerIds, query }) => {
            const { runs, nextRunId } = $.model;
            const queryRuns = $.collected.filter(({ id }) => offerIds.includes(id)).flatMap((offer) => offer.commands.filter(({ handlesQuery }) => handlesQuery).map((command) => ({ offerId: offer.id, commandId: command.id, values: {}, query })));
            return $.evolve({ runs: [...runs, ...queryRuns.map((run, index) => ({ ...run, runId: nextRunId + index }))], nextRunId: nextRunId + queryRuns.length, incompleteCommandId: null });
        },
        CompletedRun: ($, { runId }) => $.evolve({ runs: $.model.runs.filter((run) => run.runId !== runId) }),
    },
    parts: () => ({}),
});

const Offer = Html.component({
    name: 'CommandOffer',
    props: Schema.Struct({ commands: Schema.Array(RegisteredCommand), effects: ActionButton.EffectsById }),
    model: Schema.Null,
    message: OfferMessage,
    events: OfferEvent,
    reads: { registry: { provider: Registry, report: (_model, { commands }: { readonly commands: readonly RegisteredCommand[] }, id) => ({ id: id('offer'), commands }) }, locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: () => null,
    update: {
        PressedShortcut: ($, command) => $.send(Registry, Message.RequestedRun({ ...command, values: {} })),
        MountedRun: ($, { run, actionId }) =>
            $.emit(OfferEvent.Ran(run))
                .send(Registry, Message.CompletedRun({ runId: run.runId }))
                .run(...Array.fromNullishOr($.props.effects.get(run.commandId)).map((effect) => ActionButton.start(actionId, effect, $.reads.locale))),
    },
    parts: (p) => {
        const offerId = p.id('offer');
        const { runs, offers } = p.reads.registry;
        const bindings = Array.dedupeWith(
            p.props.commands.flatMap((command) => Array.fromNullishOr(command.shortcut).map((hotkey) => ({ commandId: command.id, hotkey, repeats: command.repeats }))),
            (left, right) => isSameHotkey(left.hotkey, right.hotkey),
        );
        const findCompetingOffers = (hotkey: AppHotkeyBinding) => offers.filter(({ id, commands }) => id !== offerId && commands.some(({ shortcut }) => shortcut !== undefined && isSameHotkey(shortcut, hotkey))).map(({ id }) => id);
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
export type { RegisteredCommand };
