import { isForeground } from '@rasm/web-interaction/focus/is-foreground';
import { KeyScope } from '@rasm/web-interaction/keyboard/scope';
import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { areHotkeysEqual, getHotkeyManager, type Hotkey } from '@tanstack/hotkeys';
import { Array, Effect, Equal, Function, MutableRef, Option, Order, Predicate, Record, Result, Schema, SchemaIssue, Stream, String, Struct, UndefinedOr } from 'effect';
import { AsyncResult } from 'effect/reactivity';
import { type Component, Mount, UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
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

interface ActionProperties {
    readonly id?: string | undefined;
    readonly label: string;
    readonly description?: string | undefined;
    readonly group?: string | undefined;
    readonly tone?: string | undefined;
    readonly keywords?: readonly string[] | undefined;
    readonly shortcut?: Hotkey | undefined;
    readonly disabled?: boolean | string | undefined;
    readonly result?: AsyncResult.AsyncResult<unknown, unknown> | undefined;
    readonly checked?: boolean | undefined;
    readonly repeats?: boolean | undefined;
    readonly form?: CommandForm<unknown> | undefined;
    readonly defaultAction?: string | undefined;
    readonly onQuery?: ((query: string) => unknown) | undefined;
    readonly actions?: readonly ActionProperties[] | undefined;
}

interface ActionButton<Msg> extends ActionProperties {
    readonly message?: Msg | undefined;
    readonly form?: CommandForm<Msg> | undefined;
    readonly href?: string | undefined;
    readonly part?: ((button: Html.H<Msg>['button']) => View.Input<Msg>) | undefined;
    readonly actions?: undefined;
}

interface ActionMenu<Msg> extends ActionProperties {
    readonly onQuery?: ((query: string) => Msg) | undefined;
    readonly actions: readonly (ActionButton<Msg> | ActionMenu<Msg>)[];
}

type Action<Msg> = ActionButton<Msg> | ActionMenu<Msg>;

const HotkeySchema = Schema.declare((value): value is Hotkey => Predicate.isString(value) || Predicate.isObject(value) || Array.isArray(value));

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

const OfferMessage = UiSchema.TaggedEnum({ PressedShortcut: { offerId: Schema.String, commandId: Schema.String }, MountedRun: { run: Run } });

const OfferEvent = UiSchema.TaggedEnum({ Ran: Run.fields });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [COMMANDS]

const getActionId = ({ id, label }: ActionProperties): string => id ?? label;

const toCommands = (actions: readonly ActionProperties[], parent: Pick<RegisteredCommand, 'id' | 'label' | 'handlesQuery'> | undefined): readonly RegisteredCommand[] =>
    actions.flatMap((action) => {
        const { label, description, group, tone, keywords, shortcut, disabled = false, result, checked, repeats = false, form, defaultAction, onQuery } = action;
        const prefix = parent === undefined ? '' : `${parent.id}/`;
        const id = `${prefix}${getActionId(action)}`;
        const isMenu = action.actions !== undefined && defaultAction === undefined;
        const command = {
            id,
            label,
            description,
            group,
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
        const children = toCommands(action.actions ?? [], command);
        return isMenu ? [{ ...command, actions: [] }, ...children] : [{ ...command, actions: children.filter((child) => !child.isMenu) }];
    });

const listCommands = Function.memoize((actions: readonly ActionProperties[]) => toCommands(actions, undefined));

const findAction = <Msg>(actions: readonly Action<Msg>[], id: string): Action<Msg> | undefined =>
    actions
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
    props: Schema.Struct({ commands: Schema.Array(RegisteredCommand) }),
    model: Schema.Null,
    message: OfferMessage,
    events: OfferEvent,
    reads: { registry: { provider: Registry, report: (_model, { commands }: { readonly commands: readonly RegisteredCommand[] }, id) => ({ id: id('offer'), commands }) } },
}).make({
    init: () => null,
    update: { PressedShortcut: ($, command) => $.send(Registry, Message.RequestedRun({ ...command, values: {} })), MountedRun: ($, { run }) => $.emit(OfferEvent.Ran(run)).send(Registry, Message.CompletedRun({ runId: run.runId })) },
    parts: (p) => {
        const offerId = p.id('offer');
        const { runs, offers } = p.reads.registry;
        const bindings = Array.dedupeWith(
            p.props.commands.flatMap((command) => Array.fromNullishOr(command.shortcut).map((hotkey) => ({ commandId: command.id, hotkey, repeats: command.repeats }))),
            (left, right) => areHotkeysEqual(left.hotkey, right.hotkey),
        );
        const findCompetingOffers = (hotkey: Hotkey) => offers.filter(({ id, commands }) => id !== offerId && commands.some(({ shortcut }) => shortcut !== undefined && areHotkeysEqual(shortcut, hotkey))).map(({ id }) => id);
        return {
            runs: runs.filter((run) => run.offerId === offerId),
            marker: p.part('span', (b) => b.attrs({ id: offerId, hidden: '', [OFFER_ATTRIBUTE]: '' }).onMount(CommandShortcuts({ bindings: bindings.map((binding) => ({ ...binding, competingOfferIds: findCompetingOffers(binding.hotkey) })) }).pipe(Mount.map(OfferMessage.PressedShortcut)))),
            run: p.part('span', (b, run: typeof Run.Type) => b.onMount(ClickFirstChild().pipe(Mount.map(() => OfferMessage.MountedRun({ run }))))),
        };
    },
});

const CommandRegistry = Object.assign(Registry, {
    HotkeySchema,
    Message,
    findReachableOffers,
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
    offer: <Msg>(h: Html.H<Msg>, actions: readonly Action<Msg>[], { key = 'commands' }: { readonly key?: string } = {}): View.Child<Msg, Component.Shared.Of<typeof Registry>> =>
        Offer(h, {
            key,
            props: { commands: listCommands(actions) },
            onEmit: {
                Ran: ({ commandId, values, query }) => {
                    const action = findAction(actions, commandId);
                    const messageOfQuery = query === undefined || action?.actions === undefined ? undefined : action.onQuery?.(query);
                    return action?.actions === undefined ? (action?.message ?? Option.getOrUndefined(Option.flatMap(Option.fromUndefinedOr(action?.form), (form) => form.toMessage(values)))) : messageOfQuery;
                },
            },
            view: ({ runs, run: trigger, marker }) =>
                marker(h.span).children(
                    runs.map((run) => {
                        const { href, part } = { href: undefined, part: undefined, ...findAction(actions, run.commandId) };
                        return trigger(h.span.key(`${run.runId}`), run).children(href === undefined ? part?.(h.button) : h.a.attr('href', href));
                    }),
                ),
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CommandRegistry };
export type { RegisteredCommand };
