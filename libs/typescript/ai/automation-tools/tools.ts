import { Host } from '@rasm/darwin/host';
import { Action } from '@rasm/macos-automation/action';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Event } from '@rasm/macos-automation/application/event';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { omitDefault } from '@rasm/macos-automation/omit-default';
import { Server } from '@rasm/mcp/server';
import { Array, Context, Effect, Record, Schema, SchemaGetter, SchemaTransformation, String, Struct } from 'effect';
import { Tool } from 'effect/ai';

// --- [TYPES] ---------------------------------------------------------------------------

type ShownElement =
    | (Omit<typeof Element.cases.container.Type, 'locator' | 'children'> & { readonly children: readonly ShownElement[] })
    | (Omit<typeof Element.cases.control.Type, 'locator' | 'positional' | 'children'> & { readonly children: readonly ShownElement[] })
    | (Omit<typeof Element.cases.option.Type, 'children'> & { readonly children: readonly ShownElement[] });

// --- [CONSTANTS] -----------------------------------------------------------------------

const frames = 6;
const rows = 20;
const EITHER = new Intl.ListFormat('en', { type: 'disjunction' });

// --- [MODELS] --------------------------------------------------------------------------

const At = Schema.Union([Element.Ref, Schema.NonEmptyString]).annotate({ description: 'Reference number or label path (File > Export)' });
const Sample = Schema.Array(Schema.Finite)
    .check(Schema.isMinLength(2), Schema.isMaxLength(5))
    .pipe(Schema.refine(Schema.is(Action.PointerInput.fields.pointer), { expected: '[x, y], [x, y, pressure], or [x, y, pressure, tiltX, tiltY]' }));
const Key = Schema.Union([Schema.String, Element.KeyCode])
    .annotate({ description: 'Character, key name (return, tab, escape, left, f1-f19, ...), or virtual key code' })
    .pipe(Schema.decodeTo(Element.Shortcut.fields.key, { decode: SchemaGetter.passthrough(), encode: SchemaGetter.passthrough() }));
const HoldModifiers = Schema.Array(Element.Modifier).check(Schema.isMinLength(1)).pipe(Schema.refine(Array.isReadonlyArrayNonEmpty));
const Position = Schema.Union([At, Sample]);
const Wait = Schema.Finite.check(Schema.isGreaterThan(0)).pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.durationFromMillis));
const timing = {
    hold: Schema.optionalKey(Action.Timing.hold.schema.pipe(Schema.annotateEncoded({ description: 'Milliseconds from down to up' }))),
    every: Schema.optionalKey(Action.Timing.every.schema.pipe(Schema.annotateEncoded({ description: 'Milliseconds between press starts' }))),
    jitter: Schema.optionalKey(Action.Timing.jitter.schema.pipe(Schema.annotateEncoded({ description: 'Milliseconds each start varies by, with every' }))),
    count: Action.Timing.count.annotate({ description: 'Presses, 2 a double click' }),
    edge: Action.Timing.edge.annotate({ description: 'Posts only that edge' }),
};
const Strain = Host.Pressure.mapFields(
    Struct.evolve({
        memory: (memory) => memory.mapFields(Struct.evolve({ pressure: (level) => omitDefault(level, 'DISPATCH_MEMORYPRESSURE_NORMAL') })),
        thermal: (level) => omitDefault(level, 'kOSThermalPressureLevelNominal'),
        advisory: (levels) => omitDefault(levels.pipe(Schema.decodeTo(Schema.toType(levels), { decode: SchemaGetter.passthrough(), encode: SchemaGetter.transform(Record.filter((level) => level === 'kIOSystemLoadAdvisoryLevelBad')) })), {}),
        lowPowerMode: (flag) => omitDefault(flag, false),
    }),
);
const condition = { session: Schema.optionalKey(Event.cases.session.fields.read.success), pressure: Schema.optionalKey(AutomationError.Result(Strain)) };
const Step = Schema.Union([
    Action.Step.cases.key.mapFields(
        (fields) => ({
            ...Struct.omit(fields, ['from']),
            _tag: Schema.tagDefaultOmit(fields._tag.schema.literal),
            key: Schema.optionalKey(Key),
            text: fields.text.annotate({ description: 'Typed in place of key' }),
            at: Schema.optionalKey(At.annotate({ description: 'Element typed into, key window when absent' })),
            ...timing,
        }),
        { unsafePreserveChecks: true },
    ),
    Action.Step.cases.pointer.mapFields(
        (fields) => ({
            ...Struct.omit(fields, ['from', 'windows']),
            _tag: Schema.tagDefaultOmit(fields._tag.schema.literal),
            pointer: Position.annotate({ description: 'Element, or point [x, y, pen pressure, tilt x, tilt y] in pixels of the last view image of a window, or in screen points when none is held' }),
            path: Position.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Positions moved through after pointer' }),
            button: fields.button.annotate({ description: 'left when absent, none hovers' }),
            by: fields.by.annotate({ description: 'Scroll distance [horizontal, vertical]' }),
            unit: fields.unit.annotate({ description: 'pixel when absent' }),
            ...timing,
            in: Schema.optionalKey(At.annotate({ description: 'Window of the pixels, among several viewed' })),
        }),
        { unsafePreserveChecks: true },
    ),
    Action.Step.cases.press.mapFields(
        (fields) => ({
            ...Struct.omit(fields, ['from']),
            _tag: Schema.tagDefaultOmit(fields._tag.schema.literal),
            at: At,
            action: fields.action.annotate({ description: 'Accessibility action inspect prints, press when absent' }),
            to: fields.to.annotate({ description: 'Value set, dates in ISO 8601, choices by option label, window frames as [[x, y], [width, height]]; text on the clipboard reference copies it' }),
            range: fields.range.annotate({ description: 'Text selected, or replaced by to, as { location, length } or itself' }),
        }),
        { unsafePreserveChecks: true },
    ),
    Action.Step.cases.hold.mapFields((fields) => ({ _tag: Schema.tagDefaultOmit(fields._tag.schema.literal), modifiers: HoldModifiers, hold: timing.hold.schema })),
]);
const Shown = Schema.Literals(['front', 'all', 'document', 'object']);
const Frame = Capture.Frame.mapFields(Struct.omit(['png']));
const shownChildren = omitDefault.list(Schema.suspend((): Schema.Codec<ShownElement, Schema.Json> => ShownElement));
const ShownElement = Schema.TaggedUnion({
    container: { ...Struct.omit(Element.cases.container.fields, ['_tag', 'locator', 'children']), children: shownChildren },
    control: { ...Struct.omit(Element.cases.control.fields, ['_tag', 'locator', 'positional', 'children']), children: shownChildren },
    option: { ...Struct.omit(Element.cases.option.fields, ['_tag', 'children']), children: shownChildren },
});
const ShownTree = Element.InterfaceTree.mapFields(Struct.assign({ elements: shownChildren }));
const Pasteboard = Action.Pasteboard.mapFields(Struct.omit(['locator']));
const ListedInstance = Instance.mapFields(Struct.omit(['usage', 'powerAssertions']));
const item = Schema.revealCodec(ShownElement);
const tree = ShownTree.pipe(Schema.revealCodec, Schema.optionalKey);
const Remembered = Schema.Struct({ path: Schema.String, kind: Schema.Union([InterfaceMap.Entry.fields.container.fields.kind, InterfaceMap.Entry.fields.controls.value.fields.kind]), value: Schema.optionalKey(Schema.Union([Element.AttributeValue, Element.Value])) });
const LogRecord = Schema.Struct({ timestamp: Schema.DateTimeUtcFromString, severity_text: Schema.String, scope: Schema.optionalKey(Schema.String), body: Schema.String, attributes: Schema.optionalKey(Schema.JsonObject) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const presentElement = (element: Element): ShownElement =>
    Element.match(element, {
        container: (held) => ({ ...Struct.omit(held, ['locator']), children: held.children.map(presentElement) }),
        control: (held) => ({ ...Struct.omit(held, ['locator', 'positional']), children: held.children.map(presentElement) }),
        option: (held) => ({ ...held, children: held.children.map(presentElement) }),
    });
const parameters = <Shown extends Schema.Literals<readonly string[]>>(shown: Shown) => {
    const objects = shown.literals.includes('object');
    const named = objects ? ['document', 'object'] : ['document'];
    return Schema.Struct({
        of: Schema.optionalKey(
            Schema.Union([shown, At, Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]).check(Schema.makeFilter(({ 2: wide, 3: high }: readonly [number, number, number, number]) => wide > 0 && high > 0, { expected: 'rectangle [x, y, width, height] with positive size' }))]).annotate({
                description: `front when absent, all for every target window or the whole screen without a target, ${EITHER.format(named)} by id, window number a result printed, reference number or label path, or rectangle [x, y, width, height] in pixels of the last view image of a window, or in screen points when none is held`,
            }),
        ),
        in: Schema.optionalKey(At.annotate({ description: 'Window number, reference, or label path of the window holding the rectangle, among several viewed' })),
        id: Schema.optionalKey(Schema.String.annotate({ description: objects ? 'Document URL a result prints, or object specifier' : 'Document URL a result prints' })),
        annotations: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Draws the frame and reference of each control' })),
        text: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Reads on-screen text with clickable coordinates' })),
        duration: Schema.optionalKey(Capture.fields.mode.cases.recording.fields.duration.pipe(Schema.annotateEncoded({ description: 'Milliseconds of recording, returned as key frames' }))),
        frames: Capture.fields.mode.cases.recording.fields.keyFrameLimit.annotate({ description: 'Maximum key frames, 1 the last state' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(frames))),
        into: Schema.optionalKey(ApplicationCatalog.Location.check(Schema.makeFilter((url: URL) => url.protocol === 'file:', { expected: 'absolute file path or file URL' })).pipe(Schema.annotateEncoded({ description: 'Path the recording is also written to, .mov or .mp4' }))),
    }).check(
        Schema.makeFilter(({ of, id, annotations = false, text = false, duration, into }: { readonly of?: unknown; readonly id?: string; readonly annotations?: boolean; readonly text?: boolean; readonly duration?: unknown; readonly into?: URL }) => [
            ...(duration !== undefined && (annotations || text || of === 'object') ? [{ path: ['duration'], issue: `not taken with ${EITHER.format(['annotations', 'text', ...(objects ? ['of:"object"'] : [])])}` }] : []),
            ...(into !== undefined && duration === undefined ? [{ path: ['into'], issue: 'takes duration' }] : []),
            ...(id === undefined && (of === 'document' || of === 'object') ? [{ path: ['id'], issue: `required with ${EITHER.format(named.map((each) => `of:"${each}"`))}` }] : []),
        ]),
    );
};
const applications = Tool.make('applications', {
    description: 'Lists running applications or describes one, opens one behind as target of later calls, or closes one or every one this handle opened',
    parameters: Schema.Struct({
        action: Schema.optionalKey(Schema.Literals(['list', 'open', 'close']).annotate({ description: 'list when absent' })),
        application: Schema.optionalKey(Schema.String.annotate({ description: 'Name, bundle identifier, bundle path, or instance a result printed, which open targets without launching' })),
        installed: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Names every installed application' })),
        documents: Schema.optionalKey(Schema.Array(ApplicationCatalog.Location).annotate({ description: 'Absolute paths or URLs to open, in their default application where none is named; list shows openers' })),
        arguments: Schema.optionalKey(Schema.Array(Schema.String).annotate({ description: 'Process arguments of a new instance' })),
        environment: Schema.optionalKey(Schema.Record(Schema.String, Schema.String).annotate({ description: 'Environment variables of a new instance' })),
        new: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Opens an instance beside running ones' })),
        activate: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Brings the application in front' })),
        opening: Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.Boolean, Schema.Finite, Schema.String])).annotate({ description: 'Open command parameters a described application lists' })),
        mode: Schema.optionalKey(Instance.QuitMode.annotate({ description: 'Unsaved documents at close, asking when absent, forcing kills the process' })),
        wait: Schema.optionalKey(Wait.pipe(Schema.annotateEncoded({ description: 'Maximum milliseconds close waits' }))),
    }),
    success: Schema.Struct({
        target: Schema.optionalKey(Instance.fields.instance),
        applications: Schema.Struct({ ...Struct.pick(ApplicationCatalog.Application.fields, ['name', 'url', 'drivenBy']), instances: Schema.Array(ListedInstance.mapFields(Struct.omit(['url', 'name']))), opens: Schema.URL.pipe(Schema.Array, Schema.optionalKey) }).pipe(Schema.Array, Schema.optionalKey),
        installed: Schema.optionalKey(Schema.Union([Schema.Natural, Schema.Array(Schema.String)])),
        installation: Schema.optionalKey(ApplicationCatalog.Application),
        opening: Schema.optionalKey(Installation.Dictionary.fields.command.value.fields.parameters),
        maps: Schema.optionalKey(Schema.Record(Schema.String, InterfaceMap.Coverage)),
        instances: ListedInstance.pipe(Schema.Array, Schema.optionalKey),
        launched: Schema.optionalKey(Schema.Struct({ created: omitDefault(Schema.Boolean, false), replacedOnDisk: omitDefault(Schema.Boolean, false), reply: Schema.optionalKey(Schema.Json), failed: omitDefault.list(AutomationError.Stated), otherAgents: omitDefault(Schema.Natural, 0) })),
        activation: Schema.optionalKey(AutomationError.Result(Instance.ActivationState)),
        tree,
        quit: Schema.Struct({ instance: ListedInstance, outcome: AutomationError.Result(Schema.Struct({ released: Schema.optionalKey(AutomationError.Stated) })) }).pipe(Schema.Array, Schema.optionalKey),
        unread: AutomationError.Thrown.pipe(Schema.Array, Schema.optionalKey),
        ...condition,
    }),
    failure: Schema.ErrorInstance(),
    dependencies: [Server.Handle],
})
    .annotateMerge(Context.make(Tool.Destructive, true).pipe(Context.add(Tool.Idempotent, false), Context.add(Tool.OpenWorld, false)))
    .annotate(Server.Instructions, ['Start with applications, open sets the target of later calls.', 'Results open with events, dialogs, hangs, and exits of attached applications since the last call.']);
const view = Tool.make('view', {
    description: 'Shows windows, elements, documents, or rectangles as images or key frames; rectangles and act points count pixels of the last whole window image, or screen points when none is held',
    parameters: parameters(Shown.pick(['front', 'all', 'document'])),
    success: Schema.Struct({
        captures: omitDefault.list(Capture.Outcome.mapFields(Struct.assign({ instance: Schema.optionalKey(Instance.fields.instance), frames: Schema.Array(AutomationError.Result(Frame)), movie: Schema.optionalKey(Schema.URL) }))),
        elements: item.pipe(Schema.Array, Schema.optionalKey),
        object: Schema.optionalKey(Schema.Struct({ title: Schema.String, ...Struct.pick(Frame.fields, ['width', 'height']) })),
        ...condition,
    }),
    failure: Schema.ErrorInstance(),
    dependencies: [Server.Handle],
}).annotate(Tool.Destructive, false);
const inspect = Tool.make('inspect', {
    description: 'Reads the target interface tree with references act and view take, or searches its shown and remembered items',
    parameters: Schema.Struct({
        in: Schema.optionalKey(At.annotate({ description: `Container or control read in full: menu items, ${rows} rows of a collection, text runs, control actions` })),
        find: Schema.optionalKey(Schema.String.annotate({ description: 'Text of labels, values, and help' })),
        kind: Schema.optionalKey(Element.cases.control.fields.kind.annotate({ description: 'Works with or without find' })),
        unopened: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Lists openers of menus, dialogs, or options never seen open' })),
        from: Schema.optionalKey(Element.ReadScope.cases.rows.fields.from.annotate({ description: 'First row of a collection read, 0 when absent' })),
        wait: Schema.optionalKey(Wait.pipe(Schema.annotateEncoded({ description: 'Maximum milliseconds to wait for a change since the last read' }))),
    }),
    success: Schema.Struct({
        tree,
        items: Schema.Union([item, Remembered]).pipe(Schema.Array, Schema.optionalKey),
        next: Schema.optionalKey(Schema.Struct({ in: Element.Ref, from: Element.ReadScope.cases.rows.fields.from })),
        event: Schema.optionalKey(Event.InstanceEvent),
        unread: Schema.Struct({ ref: Element.Ref, total: Schema.Natural, read: AutomationError.Result(Schema.Natural) }).pipe(Schema.Array, Schema.optionalKey),
        cursorTools: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        ...condition,
    }),
    failure: Schema.ErrorInstance(),
    dependencies: [Server.Handle],
}).annotateMerge(Context.make(Tool.Readonly, true).pipe(Context.add(Server.Instructions, ['Search with inspect find before opening a menu or dialog, act takes the paths it prints.'])));

const Tools = {
    applications,
    view,
    viewWithObject: view.setParameters(parameters(Shown)),
    inspect,
    clipboard: Tool.make('clipboard', {
        description: 'Reads the clipboard with the reference a press step takes as to, copying its text',
        success: Schema.Struct({ clipboard: Pasteboard.mapFields(Struct.assign({ ref: Element.Ref })), ...condition }),
        failure: Schema.ErrorInstance(),
        dependencies: [Server.Handle],
    }).annotate(Tool.Readonly, true),
    act: Tool.make('act', {
        description: 'Runs steps on the target in order until a step fails or goes unanswered, or the application exits. At by itself presses its element.',
        parameters: Schema.Struct({
            steps: Schema.Array(Step).check(Schema.isMinLength(1)),
            record: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Returns key frames of the run' })),
            observe: Action.Policy.fields.observe.annotate({ description: 'Requests diagnostics on failed or stalled runs, files written, foreground fallback, pixel change, or pasteboard metadata. Choose pasteboardText to also request readable text.' }),
        }),
        success: Schema.Struct({
            steps: Schema.Array(Schema.Struct({ index: Schema.Natural, opener: omitDefault(Schema.Boolean, false), outcome: Action.Outcome.fields.outcomes.value })),
            diagnosis: Action.Outcome.fields.diagnosis.schema.pipe(Schema.revealCodec, Schema.optionalKey),
            ...Struct.pick(Action.Outcome.fields, ['state', 'written', 'pasteboardChange', 'released']),
            pasteboard: Schema.optionalKey(AutomationError.Result(Pasteboard)),
            frames: Schema.optionalKey(AutomationError.Result(Schema.Array(Frame))),
            events: omitDefault.list(Event.InstanceEvent),
            ...condition,
        }),
        failure: Schema.ErrorInstance(),
        dependencies: [Server.Handle],
    }).annotateMerge(
        Context.make(Tool.Destructive, true).pipe(
            Context.add(Tool.OpenWorld, false),
            Context.add(Server.Instructions, [
                `A failed step's reason names the next call: ${(
                    [
                        { reasons: ['NotOpen', 'Absent', 'Undelivered'], next: inspect.name },
                        { reasons: ['NoChangeSeen', 'UnansweredMayHaveRun'], next: `${view.name} of front` },
                        { reasons: ['NoBackingStore', 'FrontElsewhere'], next: `${applications.name} open with activate` },
                        { reasons: ['AlreadyRunning'], next: `${applications.name} open with new` },
                    ] satisfies readonly { readonly reasons: readonly Exclude<AutomationError['reason']['_tag'], 'Cancelled' | 'Ended' | 'Reported'>[]; readonly next: string }[]
                )
                    .map(({ reasons, next }) => `${EITHER.format(reasons.map(String.uncapitalize))} -> ${next}`)
                    .join('; ')}.`,
            ]),
        ),
    ),
    execute_script: Tool.make('execute_script', {
        description: 'Runs code in the target and returns its result, or returns early at a prompt, hang, or exit',
        parameters: Schema.Struct({ code: Schema.String }),
        success: Schema.Struct({ result: Schema.OptionFromOptionalKey(Schema.Json), written: Schema.optionalKey(Action.Written), released: Schema.optionalKey(AutomationError.Thrown) }),
        failure: Schema.ErrorInstance(),
        dependencies: [Server.Handle],
    }).annotate(Tool.OpenWorld, false),
    diagnostics: Tool.make('diagnostics', {
        description: 'Reads newest log lines of this server, or of an application beside its crash and hang reports, samples, and unified log entries',
        parameters: Schema.Struct({
            application: Schema.optionalKey(Schema.String.annotate({ description: 'This server when absent' })),
            since: Schema.optionalKey(AutomationClient.Diagnostics.payloadSchema.fields.since.schema.pipe(Schema.annotateEncoded({ description: 'Milliseconds back, at most to instance launch' }))),
            limit: AutomationClient.Diagnostics.payloadSchema.fields.limit.annotate({ description: 'Maximum entries of each kind' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(50))),
            find: AutomationClient.Diagnostics.payloadSchema.fields.find.annotate({ description: 'Text in log lines and entries, ignoring case' }),
        }),
        success: AutomationClient.Diagnostics.successSchema.mapFields(
            Struct.evolve({ reports: () => omitDefault.list(Instance.Report), samples: () => omitDefault.list(Schema.URL), logs: (logs) => Schema.Array(logs.value.mapFields(({ file }) => ({ file, entry: Schema.Union([LogRecord, Schema.String]) }))), unreadable: () => omitDefault.list(AutomationError.Stated) }),
        ),
        failure: Schema.ErrorInstance(),
        dependencies: [Server.Handle],
    }).annotate(Tool.Readonly, true),
    LogRecord,
    frames,
    rows,
    presentElement,
    presentTree: (held: typeof Element.InterfaceTree.Type): typeof ShownTree.Type => ({ ...held, elements: held.elements.map(presentElement) }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tools };
