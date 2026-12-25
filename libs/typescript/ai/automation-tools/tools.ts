import { Host } from '@rasm/darwin/host';
import { Action } from '@rasm/macos-automation/action';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { InterfaceQuery } from '@rasm/macos-automation/interface/query';
import { Shortcut } from '@rasm/macos-automation/interface/shortcut';
import { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import { omitDefault } from '@rasm/macos-automation/omit-default';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Server, ServerHandle } from '@rasm/mcp/server';
import { Array, Context, Effect, Match, Predicate, Record, Schema, SchemaGetter, SchemaTransformation, Struct } from 'effect';
import { Tool } from 'effect/ai';

// --- [VALUES] --------------------------------------------------------------------------

const EITHER = new Intl.ListFormat('en', { type: 'disjunction' });
const frames = 6;
const HIDDEN = { container: ['locator'], control: ['locator', 'positional'], option: [] } as const;
const IDENTIFIED_BY = { document: 'Document URL a result prints', object: 'object specifier' } as const;
const rows = 20;

// --- [TYPES] ---------------------------------------------------------------------------

type ShownElement = { readonly [Tag in keyof typeof HIDDEN]: Omit<(typeof InterfaceElement.cases)[Tag]['Type'], (typeof HIDDEN)[Tag][number] | 'children'> & { readonly children: readonly ShownElement[] } }[keyof typeof HIDDEN];

// --- [INPUTS]

const At = Schema.Union([InterfaceElement.Ref, Schema.NonEmptyString]).annotate({ description: 'Reference number or label path (File > Export)' });
const ActionTarget = Schema.Union([Action.Target, Schema.NonEmptyString]).annotate({ description: 'Reference number, label path (File > Export), or session reference from an Accessibility hit test' });
const Image = Schema.String.check(Schema.isUUID());
const Space = Schema.optionalKey(Schema.Union([Schema.Literal('screen'), Image])).annotate({ description: 'Image ID from view or act, or screen for absolute screen points. Omit to use the latest image of the selected window when available.' });
const Sample = Schema.Array(Schema.Finite)
    .check(Schema.isMinLength(2), Schema.isMaxLength(5))
    .pipe(Schema.refine(Schema.is(Action.Gesture.fields.pointer), { expected: '[x, y], [x, y, pressure], or [x, y, pressure, tiltX, tiltY]' }));
const Key = Schema.Union([Schema.String, Shortcut.KeyCode])
    .annotate({ description: 'Character, key name (return, tab, escape, left, f1-f20, ...), or virtual key code' })
    .pipe(Schema.decodeTo(Shortcut.fields.key, { decode: SchemaGetter.passthrough(), encode: SchemaGetter.passthrough() }));
const HoldModifiers = Schema.Array(Shortcut.Modifier).check(Schema.isMinLength(1)).pipe(Schema.refine(Array.isReadonlyArrayNonEmpty));
const Position = Schema.Union([ActionTarget, Sample]);
const Movie = ApplicationCatalog.Location.check(Schema.makeFilter((url: URL) => url.protocol === 'file:', { expected: 'absolute file path or file URL' }));
const Wait = Schema.Finite.check(Schema.isGreaterThan(0)).pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.durationFromMillis));
const timing = {
    hold: Schema.optionalKey(Action.Gesture.fields.hold.schema.pipe(Schema.annotateEncoded({ description: 'Milliseconds from down to up' }))),
    every: Schema.optionalKey(Action.Gesture.fields.every.schema.pipe(Schema.annotateEncoded({ description: 'Milliseconds between press starts' }))),
    jitter: Schema.optionalKey(Action.Gesture.fields.jitter.schema.pipe(Schema.annotateEncoded({ description: 'Milliseconds each start varies by, with every' }))),
    count: Action.Gesture.fields.count.annotate({ description: 'Presses, 2 a double click' }),
    edge: Action.Gesture.fields.edge.annotate({ description: 'Posts only that edge' }),
};

const Step = Schema.Union([
    Action.Step.cases.key.mapFields(
        (fields) => ({
            ...fields,
            _tag: Schema.tagDefaultOmit(fields._tag.schema.literal),
            key: Schema.optionalKey(Key),
            text: fields.text.annotate({ description: 'Text to insert. Use key for navigation or a shortcut.' }),
            at: Schema.optionalKey(ActionTarget.annotate({ description: 'Reference number, label path, or session reference from inspect. Omit to use the target application’s focused control.' })),
            from: fields.from.annotate({ description: 'First macOS route allowed. Choose window to send input directly to the target window.' }),
            ...timing,
        }),
        { unsafePreserveChecks: true },
    ),
    Action.Step.cases.pointer.mapFields(
        (fields) => ({
            ...Struct.omit(fields, ['windows']),
            _tag: Schema.tagDefaultOmit(fields._tag.schema.literal),
            pointer: Position.annotate({ description: 'Element or [x, y] point, with optional pen pressure and tilt' }),
            path: Position.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Positions moved through after pointer' }),
            button: fields.button.annotate({ description: 'left when absent, none hovers, 3 to 31 an auxiliary button by its macOS number' }),
            by: fields.by.annotate({ description: 'Scroll distance [horizontal, vertical]' }),
            unit: fields.unit.annotate({ description: 'pixel when absent' }),
            ...timing,
            in: Schema.optionalKey(At.annotate({ description: 'Window number or reference for coordinate input. Identifies the window when several are visible.' })),
            space: Space,
            from: fields.from.annotate({ description: 'First macOS route allowed. Choose window for a position inside a custom drawing or canvas.' }),
        }),
        { unsafePreserveChecks: true },
    ),
    Action.Step.cases.press.mapFields(
        (fields) => ({
            ...fields,
            _tag: Schema.tagDefaultOmit(fields._tag.schema.literal),
            at: ActionTarget,
            action: fields.action.annotate({ description: 'Accessibility action inspect prints, press when absent' }),
            to: fields.to.annotate({ description: 'Value set, dates in ISO 8601, choices by option label, window frames as [[x, y], [width, height]]; text on the clipboard reference copies it' }),
            range: fields.range.annotate({ description: 'Text selected, or replaced by to, as { location, length } or itself' }),
            from: fields.from.annotate({ description: 'First macOS route allowed for the action.' }),
        }),
        { unsafePreserveChecks: true },
    ),
    Action.Step.cases.hold.mapFields((fields) => ({ _tag: Schema.tagDefaultOmit(fields._tag.schema.literal), modifiers: HoldModifiers, hold: timing.hold.schema })),
]);
const Shown = Schema.Literals(['front', 'all', 'document', 'object']);
const Rectangle = Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]).check(Schema.makeFilter(({ 2: wide, 3: high }: readonly [number, number, number, number]) => wide > 0 && high > 0, { expected: 'rectangle [x, y, width, height] with positive size' }));

// --- [RESULTS]

const Strain = Host.Pressure.mapFields(
    Struct.evolve({
        memory: (memory) => memory.mapFields(Struct.evolve({ pressure: (level) => omitDefault(level, 'DISPATCH_MEMORYPRESSURE_NORMAL') })),
        thermal: (level) => omitDefault(level, 'kOSThermalPressureLevelNominal'),
        advisory: (levels) => omitDefault(levels.pipe(Schema.decodeTo(Schema.toType(levels), { decode: SchemaGetter.passthrough(), encode: SchemaGetter.transform(Record.filter((level) => level === 'kIOSystemLoadAdvisoryLevelBad')) })), {}),
        lowPowerMode: (flag) => omitDefault(flag, false),
    }),
);
const condition = { session: Schema.optionalKey(AutomationRpcs.Session), pressure: Schema.optionalKey(AutomationError.Result(Strain)) };
const ShownFrame = Capture.Frame.mapFields((fields) => ({ ...Struct.omit(fields, ['png']), image: Schema.optionalKey(Image).annotate({ description: 'Pixel coordinates in this image can be passed to space' }) }));

const Label = Schema.Union([Schema.String, InterfaceElement.cases.control.fields.label.schema]).pipe(
    Schema.decodeTo(Schema.toType(InterfaceElement.cases.control.fields.label.schema), SchemaTransformation.transform({ decode: (given) => (Predicate.isString(given) ? { text: given } : given), encode: (label) => (label.source === undefined ? label.text : label) })),
);

const isInt = Schema.is(Schema.Int);
const isFrame = Schema.is(InterfaceElement.Frame);

const ShownValue = Schema.Union([InterfaceElement.Value, InterfaceElement.AttributeValue]).pipe(
    Schema.decodeTo(
        InterfaceElement.AttributeValue,
        SchemaTransformation.transform<typeof InterfaceElement.AttributeValue.Type, typeof InterfaceElement.Value.Type | typeof InterfaceElement.AttributeValue.Type>({
            decode: Match.type<typeof InterfaceElement.Value.Type | typeof InterfaceElement.AttributeValue.Type>().pipe(
                Match.withReturnType<typeof InterfaceElement.AttributeValue.Type>(),
                Match.when(Predicate.isBoolean, (value) => ({ _tag: 'bool', value })),
                Match.when(Predicate.isNumber, (value) => (isInt(value) ? { _tag: 'integer', value } : { _tag: 'real', value })),
                Match.when(Predicate.isString, (value) => ({ _tag: 'text', value })),
                Match.when(isFrame, (value) => ({ _tag: 'rect', value })),
                Match.orElse((value: typeof InterfaceElement.AttributeValue.Type) => value),
            ),
            encode: (value) => (value._tag === 'bool' || value._tag === 'integer' || value._tag === 'real' || value._tag === 'text' || value._tag === 'rect' ? value.value : value),
        }),
    ),
);
const shownChildren = omitDefault(Schema.Array(Schema.suspend((): Schema.Codec<ShownElement, Schema.Json> => ShownElement)), []);
const ShownElement: Schema.Codec<ShownElement, Schema.Json> = Schema.Union([
    Schema.Struct({ ...Struct.omit(InterfaceElement.cases.container.fields, ['children', ...HIDDEN.container]), _tag: Schema.tagDefaultOmit(InterfaceElement.cases.container.fields._tag.schema.literal), children: shownChildren }),
    Schema.Struct({ ...Struct.omit(InterfaceElement.cases.control.fields, ['children', ...HIDDEN.control]), _tag: Schema.tagDefaultOmit(InterfaceElement.cases.control.fields._tag.schema.literal), label: Schema.optionalKey(Label), value: Schema.optionalKey(ShownValue), children: shownChildren }),
    Schema.Struct({ ...Struct.omit(InterfaceElement.cases.option.fields, ['children', ...HIDDEN.option]), _tag: Schema.tagDefaultOmit(InterfaceElement.cases.option.fields._tag.schema.literal), children: shownChildren }),
]);
const ShownTree = InterfaceTree.mapFields(Struct.assign({ elements: shownChildren }));
const Pasteboard = Action.Pasteboard.mapFields(Struct.omit(['locator']));
const ListedInstance = Instance.mapFields(Struct.omit(['usage', 'powerAssertions']));
const tree = ShownTree.pipe(Schema.revealCodec, Schema.optionalKey);
const Recalled = Schema.Struct({ ref: InterfaceElement.Ref, kind: Schema.Union([InterfaceMap.Entry.fields.container.fields.kind, InterfaceMap.Entry.fields.controls.value.fields.kind]), label: Schema.optionalKey(Schema.String), value: Schema.optionalKey(InterfaceElement.Value) });
const LogRecord = Schema.Struct({ timestamp: Schema.DateTimeUtcFromString, severity_text: Schema.String, scope: Schema.optionalKey(Schema.String), body: Schema.String, attributes: Schema.optionalKey(Schema.JsonObject) });

// --- [TOOLS]

const isIdentified = Schema.is(Shown.pick(['document', 'object']));
const isObject = Schema.is(Shown.pick(['object']));
const isRectangle = Schema.is(Rectangle);

const parameters = (shown: Schema.Literals<readonly (typeof Shown.literals)[number][]>) => {
    const named = shown.literals.filter(isIdentified);
    const objects = named.some(isObject);
    return Schema.Struct({
        of: Schema.optionalKey(Schema.Union([shown, At, Rectangle]).annotate({ description: `front when absent, all for every target window or the whole screen without a target, ${EITHER.format(named)} by id, window number, reference number, label path, or rectangle [x, y, width, height]` })),
        in: Schema.optionalKey(At.annotate({ description: 'Window number, reference, or label path of the window holding the rectangle, among several viewed' })),
        space: Space,
        id: Schema.optionalKey(Schema.String.annotate({ description: named.map((each) => IDENTIFIED_BY[each]).join(', or ') })),
        annotations: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Draws the frame and reference of each control' })),
        text: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Reads on-screen text with clickable coordinates' })),
        duration: Schema.optionalKey(Capture.fields.mode.cases.recording.fields.duration.pipe(Schema.annotateEncoded({ description: 'Milliseconds of recording, returned as key frames' }))),
        frames: Capture.fields.mode.cases.recording.fields.keyFrameLimit.annotate({ description: 'Maximum key frames, 1 the last state' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(frames))),
        into: Schema.optionalKey(Movie.pipe(Schema.annotateEncoded({ description: 'Path the recording is also written to, .mov or .mp4' }))),
    }).check(
        Schema.makeFilter(({ of, id, space, annotations = false, text = false, duration, into }) => [
            ...(duration !== undefined && (annotations || text || isObject(of)) ? [{ path: ['duration'], issue: `not taken with ${EITHER.format(['annotations', 'text', ...(objects ? ['of:"object"'] : [])])}` }] : []),
            ...(into !== undefined && duration === undefined ? [{ path: ['into'], issue: 'takes duration' }] : []),
            ...(id === undefined && isIdentified(of) ? [{ path: ['id'], issue: `required with ${EITHER.format(named.map((each) => `of:"${each}"`))}` }] : []),
            ...(space !== undefined && !isRectangle(of) ? [{ path: ['space'], issue: 'takes a rectangle in of' }] : []),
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
        activate: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Brings the application in front, which steps and views work without' })),
        opening: Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.Boolean, Schema.Finite, Schema.String])).annotate({ description: 'Open command parameters a described application lists' })),
        mode: Schema.optionalKey(Instance.QuitMode.annotate({ description: 'Unsaved documents at close, asking when absent, forcing kills the process' })),
        wait: Schema.optionalKey(Wait.pipe(Schema.annotateEncoded({ description: 'Maximum milliseconds close waits before it answers with the application still running, 30000 when absent' }))),
    }),
    success: Schema.Struct({
        target: Schema.optionalKey(Instance.fields.instance),
        applications: Schema.Struct({ ...Struct.pick(ApplicationCatalog.Application.fields, ['name', 'url', 'drivenBy']), instances: Schema.Array(ListedInstance.mapFields(Struct.omit(['url', 'name']))), opens: omitDefault.optional(Schema.Array(Schema.URL), []) }).pipe(Schema.Array, Schema.optionalKey),
        installed: Schema.optionalKey(Schema.Union([Schema.Natural, Schema.Array(Schema.String)])),
        installation: Schema.optionalKey(ApplicationCatalog.Application),
        opening: Schema.optionalKey(Installation.Dictionary.fields.command.value.fields.parameters),
        maps: omitDefault.optional(Schema.Record(Schema.String, InterfaceMap.Coverage), {}),
        instances: ListedInstance.pipe(Schema.Array, Schema.optionalKey),
        launched: omitDefault.optional(Schema.Struct({ created: omitDefault(Schema.Boolean, false), replacedOnDisk: omitDefault(Schema.Boolean, false), reply: Schema.optionalKey(Schema.Json), failed: omitDefault(Schema.Array(AutomationError.Json), []), otherAgents: omitDefault(Schema.Natural, 0) }), {}),
        activation: Schema.optionalKey(AutomationError.Result(Instance.ActivationState)),
        tree,
        quit: Schema.Struct({ instance: ListedInstance, outcome: AutomationError.Result(Schema.Struct({ released: Schema.optionalKey(AutomationError.Json) })) }).pipe(Schema.Array, Schema.optionalKey),
        unread: omitDefault.optional(Schema.Array(AutomationError.Thrown), []),
        ...condition,
    }),
    failure: Schema.ErrorInstance(),
    dependencies: [ServerHandle],
})
    .annotateMerge(Context.make(Tool.Destructive, true).pipe(Context.add(Tool.Idempotent, false), Context.add(Tool.OpenWorld, false)))
    .annotate(Server.Instructions, ['Start with applications, open sets the target of later calls.', 'Results open with events, dialogs, hangs, and exits of attached applications since the last call.']);
const view = Tool.make('view', {
    description: 'Shows windows, elements, documents, or rectangles as images or key frames. Use the returned image ID for pixel coordinates.',
    parameters: parameters(Shown),
    success: Schema.Struct({
        captures: omitDefault(Schema.Array(Capture.Outcome.mapFields(Struct.assign({ instance: Schema.optionalKey(Instance.fields.instance), frames: Schema.Array(AutomationError.Result(ShownFrame)), movie: Schema.optionalKey(Schema.URL) }))), []),
        elements: omitDefault.optional(Schema.Array(ShownElement), []),
        object: Schema.optionalKey(Schema.Struct({ title: Schema.String, ...Struct.pick(ShownFrame.fields, ['width', 'height']) })),
        ...condition,
    }),
    failure: Schema.ErrorInstance(),
    dependencies: [ServerHandle],
}).annotate(Tool.Destructive, false);
const inspect = Tool.make('inspect', {
    description: 'Reads or searches the target interface, or asks macOS which accessible element is at a point',
    parameters: Schema.Struct({
        in: Schema.optionalKey(At.annotate({ description: `Window for a point hit test. For an interface read, container or control read in full: menu items, ${rows} rows of a collection, text runs, control actions.` })),
        at: Schema.optionalKey(InterfaceElement.Point.annotate({ description: 'Point [x, y] to hit test. Access depends on what the application exposes through macOS Accessibility.' })),
        space: Space,
        find: Schema.optionalKey(Schema.String.annotate({ description: 'Text of labels, values, and help' })),
        kind: Schema.optionalKey(InterfaceElement.cases.control.fields.kind.annotate({ description: 'Works with or without find' })),
        unopened: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Lists openers of menus, dialogs, or options never seen open' })),
        from: Schema.optionalKey(InterfaceTree.Scope.cases.rows.fields.from.annotate({ description: 'First row of a collection read, 0 when absent' })),
        wait: Schema.optionalKey(Wait.pipe(Schema.annotateEncoded({ description: 'Maximum milliseconds to wait for a change since the last read' }))),
    }).check(
        Schema.makeFilter(({ at, space, find, kind, unopened, from, wait }) => (at === undefined ? space === undefined : find === undefined && kind === undefined && unopened !== true && from === undefined && wait === undefined), {
            expected: 'point with optional image space and window, or interface search and wait parameters',
        }),
    ),
    success: Schema.Struct({
        tree,
        hit: Schema.optionalKey(
            InterfaceQuery.Results.mapFields((fields) => ({ ...fields, at: InterfaceElement.Point, window: Schema.optionalKey(InterfaceElement.WindowNumber), matches: Schema.Array(fields.matches.value.mapFields(Struct.assign({ actions: AutomationError.Result(Schema.Array(InterfaceQuery.Action)) }))) })),
        ),
        items: ShownElement.pipe(Schema.Array, Schema.optionalKey),
        remembered: Schema.optionalKey(Schema.Record(Schema.String, Schema.Array(Recalled)).annotate({ description: 'Items no read shows, under the path of their container; act and view take each ref' })),
        next: Schema.optionalKey(Schema.Struct({ in: InterfaceElement.Ref, from: InterfaceTree.Scope.cases.rows.fields.from })),
        event: Schema.optionalKey(InstanceEvent.fields.change),
        unread: omitDefault.optional(Schema.Array(Schema.Struct({ ref: InterfaceElement.Ref, total: Schema.Natural, read: AutomationError.Result(Schema.Natural) })), []),
        cursorTools: omitDefault.optional(Schema.Array(Schema.String), []),
        ...condition,
    }),
    failure: Schema.ErrorInstance(),
    dependencies: [ServerHandle],
}).annotateMerge(Context.make(Tool.Readonly, true).pipe(Context.add(Server.Instructions, ['Search with inspect find before opening a menu or dialog, act takes each ref or path it prints.'])));

const Tools = {
    applications,
    view: (rendersObjects: boolean) => view.setParameters(parameters(Schema.Literals(Shown.literals.filter((shown) => rendersObjects || shown !== 'object')))),
    inspect,
    clipboard: Tool.make('clipboard', {
        description: 'Reads the clipboard with the reference a press step takes as to, copying its text',
        success: Schema.Struct({ clipboard: Pasteboard.mapFields(Struct.assign({ ref: InterfaceElement.Ref })), ...condition }),
        failure: Schema.ErrorInstance(),
        dependencies: [ServerHandle],
    }).annotate(Tool.Readonly, true),
    act: Tool.make('act', {
        description: 'Runs steps in the target application in order until a step fails, goes unanswered, or the application exits. Use at for an element action, pointer for a position or gesture, and text or key for typing or a shortcut.',
        parameters: Schema.Struct({
            steps: Schema.Array(Step).check(Schema.isMinLength(1)),
            through: Action.fields.through.annotate({ description: 'Last macOS route allowed for this call. Use window to allow targeted window input while excluding temporary focus.' }),
            record: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Returns key frames of the run' })),
            into: Schema.optionalKey(Movie.pipe(Schema.annotateEncoded({ description: 'Path the run is recorded to beside its key frames, .mov or .mp4, a recording begun at a later step taking its index as suffix' }))),
            observe: Action.fields.observe.annotate({ description: 'Requests diagnostics on failed or stalled runs, files written, the front for a step that needs its application there, pixel change, or pasteboard metadata. Choose pasteboardText to also request readable text.' }),
        }),
        success: Schema.Struct({
            steps: Schema.Array(Schema.Struct({ index: Schema.Natural, opener: omitDefault(Schema.Boolean, false), outcome: Action.Outcome.fields.outcomes.value })),
            diagnosis: Action.Outcome.fields.diagnosis.schema.pipe(Schema.revealCodec, Schema.optionalKey),
            ...Struct.pick(Action.Outcome.fields, ['state', 'pasteboardChange', 'released']),
            written: Schema.URL.pipe(Schema.Array, Schema.optionalKey),
            pasteboard: Schema.optionalKey(AutomationError.Result(Pasteboard)),
            frames: omitDefault.optional(Schema.Array(ShownFrame), []),
            unread: omitDefault.optional(Schema.Array(AutomationError.Thrown).annotate({ description: 'Written files or key frames of a part of the run that could not be read, beside those that could' }), []),
            movies: omitDefault.optional(Schema.Array(Schema.URL), []),
            events: omitDefault(Schema.Array(InstanceEvent.fields.change), []),
            ...condition,
        }),
        failure: Schema.ErrorInstance(),
        dependencies: [ServerHandle],
    }).annotateMerge(
        Context.make(Tool.Destructive, true).pipe(
            Context.add(Tool.OpenWorld, false),
            Context.add(Server.Instructions, [
                `A failed step's reason names the next call: ${(
                    [
                        { reasons: ['notOpen', 'absent', 'undelivered'], next: inspect.name },
                        { reasons: ['noChangeSeen', 'unansweredMayHaveRun', 'outsideWindow'], next: `${view.name} of front` },
                        { reasons: ['noBackingStore'], next: `${applications.name} open with activate` },
                        { reasons: ['startsWindowDrag'], next: 'press with to' },
                        { reasons: ['foregroundRequired'], next: 'act with observe foreground' },
                        { reasons: ['hardwareButtonHeld'], next: 'the same step again' },
                        { reasons: ['alreadyRunning'], next: `${applications.name} open with new` },
                    ] satisfies readonly { readonly reasons: readonly Exclude<AutomationError['reason']['_tag'], 'cancelled' | 'ended' | 'foreign' | 'reported'>[]; readonly next: string }[]
                )
                    .map(({ reasons, next }) => `${EITHER.format(reasons)} -> ${next}`)
                    .join('; ')}.`,
                'Steps act on the target behind other applications, so open without activate and observe foreground only where a reason names it.',
            ]),
        ),
    ),
    execute_script: Tool.make('execute_script', {
        description: 'Runs code in the target and returns its result, or returns early at a prompt, hang, or exit',
        parameters: Schema.Struct({ code: Schema.String }),
        success: Schema.Struct({ result: Schema.OptionFromOptionalKey(Schema.Json), written: omitDefault.optional(Action.Written, []), released: Schema.optionalKey(AutomationError.Thrown) }),
        failure: Schema.ErrorInstance(),
        dependencies: [ServerHandle],
    }).annotate(Tool.OpenWorld, false),
    diagnostics: Tool.make('diagnostics', {
        description: 'Reads newest log lines of this server, or of an application beside its crash and hang reports, samples, and unified log entries',
        parameters: Schema.Struct({
            application: Schema.optionalKey(Schema.String.annotate({ description: 'This server when absent' })),
            since: Schema.optionalKey(AutomationRpcs.Diagnostics.payloadSchema.fields.since.schema.pipe(Schema.annotateEncoded({ description: 'Milliseconds back, at most to instance launch' }))),
            limit: AutomationRpcs.Diagnostics.payloadSchema.fields.limit.annotate({ description: 'Maximum entries of each kind' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(50))),
            find: AutomationRpcs.Diagnostics.payloadSchema.fields.find.annotate({ description: 'Text in log lines and entries, ignoring case' }),
        }),
        success: AutomationRpcs.Diagnostics.successSchema.mapFields(
            Struct.evolve({
                reports: () => omitDefault(Schema.Array(Instance.CrashReport), []),
                samples: () => omitDefault(Schema.Array(Schema.URL), []),
                logs: (logs) => Schema.Array(logs.value.mapFields(({ file }) => ({ file, entry: Schema.Union([LogRecord, Schema.String]) }))),
                unreadable: () => omitDefault(Schema.Array(AutomationError.Json), []),
            }),
        ),
        failure: Schema.ErrorInstance(),
        dependencies: [ServerHandle],
    }).annotate(Tool.Readonly, true),
    LogRecord,
    frames,
    rows,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tools };
