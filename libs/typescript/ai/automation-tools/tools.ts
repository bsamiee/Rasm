import { DarwinHost } from '@rasm/darwin/host';
import { Action } from '@rasm/macos-automation/action';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map';
import { InterfaceQuery } from '@rasm/macos-automation/interface/query';
import { Shortcut } from '@rasm/macos-automation/interface/shortcut';
import { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import { omitDefault } from '@rasm/macos-automation/omit-default';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Annotations } from '@rasm/mcp/annotations';
import { Handle } from '@rasm/mcp/handle';
import { LogFile } from '@rasm/telemetry/logs/file';
import { Array, Context, Effect, Match, Option, Predicate, Record, Schema, SchemaGetter, SchemaIssue, SchemaTransformation, Struct } from 'effect';
import { Tool, Toolkit } from 'effect/ai';

// --- [VALUES] --------------------------------------------------------------------------

const DISJUNCTION = new Intl.ListFormat('en', { type: 'disjunction' });
const HIDDEN = { container: ['locator'], control: ['locator', 'positional'], option: [] } as const;
const IDENTIFIED_BY = { document: 'Document URL a result prints', object: 'object specifier' } as const;

const REQUESTS = {
    open: { by: 'action:"open"', reads: ['application', 'documents', 'arguments', 'environment', 'new', 'activate', 'presentation', 'openParameters', 'within'] },
    close: { by: 'action:"close"', reads: ['application', 'quitMode', 'wait'] },
    list: { by: 'action:"list" without application', reads: ['documents', 'installed'] },
    describe: { by: 'application alone', reads: ['application'] },
} as const;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [INPUTS]

const ElementTarget = Schema.Union([InterfaceElement.Ref, Schema.NonEmptyString]).annotate({ description: 'Reference number or label path (File > Export)' });
const WindowTarget = Schema.Union([InterfaceQuery.fields.root.schema.cases.window, ElementTarget]).annotate({ description: 'Window number, control reference or label path. Use a window root to choose a window by ID when a control has that number.' });
const ActionTarget = Schema.Union([InterfaceQuery.Target, Schema.NonEmptyString]).annotate({ description: 'Reference number, label path (File > Export), or session reference from inspect' });
const Image = Schema.String.check(Schema.isUUID());
const Space = Schema.optionalKey(Schema.Union([Schema.Literal('screen'), Image])).annotate({ description: 'Image ID from view or act, or screen for desktop points. Omit for the latest whole window image, falling back to its latest crop. Take a new image if the latest capture has stale bounds.' });

const Key = Schema.Union([Schema.String, Shortcut.PhysicalKeyCode])
    .annotate({ description: 'Character, key name (return, tab, escape, left, f1-f20, ...), or virtual key code' })
    .pipe(Schema.decodeTo(Action.Step.cases.key.fields.key.schema, { decode: SchemaGetter.passthrough(), encode: SchemaGetter.passthrough() }));

const Position = Schema.Union([ActionTarget, Action.PointerInput.fields.pointer]).pipe(Schema.catchDecoding((cause) => Effect.fail(new SchemaIssue.InvalidValue({ expected: 'an element, point or pen sample', cause }))));
const FileLocation = ApplicationCatalog.Location.check(Schema.makeFilter((url: URL) => url.protocol === 'file:', { expected: 'absolute file path or file URL' }));

const timing = {
    hold: Schema.optionalKey(Action.PointerInput.fields.hold.schema.pipe(Schema.annotateEncoded({ description: 'Milliseconds from down to up' }))),
    every: Schema.optionalKey(Action.PointerInput.fields.every.schema.pipe(Schema.annotateEncoded({ description: 'Milliseconds between press starts' }))),
    jitter: Schema.optionalKey(Action.PointerInput.fields.jitter.schema.pipe(Schema.annotateEncoded({ description: 'Milliseconds each start varies by, with every' }))),
    count: Action.PointerInput.fields.count.annotate({ description: 'Presses, 2 a double click' }),
    edge: Action.PointerInput.fields.edge.annotate({ description: 'Posts only that edge' }),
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
            pointer: Position.pipe(Schema.annotateEncoded({ description: 'Element, [x, y], [x, y, pressure], [x, y, pressure, tiltX, tiltY] or a sample with at and named pen fields' })),
            path: Position.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Positions after pointer. Count repeats the path. Supply pen data on every point of a pen gesture.' }),
            stylus: fields.stylus.annotate({ description: 'Tablet and pointing device for a pen gesture, including hover' }),
            button: fields.button.annotate({ description: 'left when absent, none hovers, 3 to 31 an auxiliary button by its macOS number' }),
            by: fields.by.annotate({ description: 'Scroll distance [horizontal, vertical] with an optional third axis. All zeros lift a single pixel scroll. Omit path and pen data.' }),
            unit: fields.unit.annotate({ description: 'pixel when absent' }),
            ...timing,
            in: Schema.optionalKey(WindowTarget),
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
            action: fields.action.annotate({ description: 'Accessibility action inspect prints, press when absent. AXRaise requires observe: ["foreground"].' }),
            to: Schema.optionalKey(
                Schema.Union([InterfaceElement.Scalar, ...Record.values(Struct.evolve(Action.Copied.cases, { files: (files) => files.mapFields(Struct.assign({ urls: Schema.NonEmptyArray(FileLocation) })), image: (image) => image.mapFields(Struct.assign({ data: Schema.Uint8ArrayFromBase64 })) }))]),
            ).annotate({ description: 'Value to set. Use { date: "ISO 8601 timestamp" } for a date, an option label for a choice or [[x, y], [width, height]] for a window frame. A clipboard reference copies text, styled HTML, files by path or a picture in base64.' }),
            range: fields.range.annotate({ description: 'Text selected, or replaced by to, as { location, length } or itself' }),
            from: fields.from.annotate({ description: 'First macOS route allowed for the action.' }),
        }),
        { unsafePreserveChecks: true },
    ),
    Action.Step.cases.hold.mapFields((fields) => ({ ...fields, _tag: Schema.tagDefaultOmit(fields._tag.schema.literal), hold: timing.hold.schema })),
]);

const ViewSubject = Schema.Literals(['front', 'all', 'document', 'object']);
const Rectangle = Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]).check(Schema.makeFilter((rectangle) => rectangle[2] > 0 && rectangle[3] > 0, { expected: 'rectangle [x, y, width, height] with positive size' }));

// --- [RESULTS]

const ReportedPressure = DarwinHost.Pressure.mapFields(
    Struct.evolve({
        memory: ({ schema }) => Schema.optionalKey(schema.mapFields(Struct.evolve({ pressure: (level) => omitDefault(level, 'DISPATCH_MEMORYPRESSURE_NORMAL') }))),
        thermal: ({ schema }) => omitDefault(schema, 'kOSThermalPressureLevelNominal', { decode: 'absent' }),
        loadAdvisory: ({ schema }) => omitDefault(schema.pipe(Schema.decodeTo(Schema.toType(schema), { decode: SchemaGetter.passthrough(), encode: SchemaGetter.transform(Record.filter((level) => level === 'kIOSystemLoadAdvisoryLevelBad')) })), {}, { decode: 'absent' }),
        lowPowerMode: (flag) => omitDefault(flag, false),
    }),
);

const hostState = { session: Schema.optionalKey(AutomationRpcs.LoginSession).annotate({ description: 'Reported session restrictions. An omitted session gives no assurance of availability.' }), pressure: Schema.optionalKey(AutomationError.Result(ReportedPressure)) };
const ShownImage = Capture.Image.mapFields((fields) => ({ ...Struct.omit(fields, ['png']), image: Schema.optionalKey(Image).annotate({ description: 'Pixel coordinates in this image can be passed to space' }) }));

const encodeOnly = SchemaGetter.forbidden<never, unknown>(() => 'Tool results are written, never read');
const Label = Schema.Union([Schema.String, InterfaceElement.cases.control.fields.label.schema]).pipe(Schema.decodeTo(Schema.toType(InterfaceElement.cases.control.fields.label.schema), { decode: encodeOnly, encode: SchemaGetter.transform((label) => (label.source === undefined ? label.text : label)) }));

const flattenScalar = Match.type<typeof InterfaceElement.AttributeValue.Type>().pipe(
    Match.tag('bool', 'real', 'text', 'rect', 'unsigned', 'url', ({ value }) => value),
    Match.tag('integer', ({ value }) => {
        const number = Number(value);
        return Number.isSafeInteger(number) ? number : value;
    }),
    Match.tag('date', ({ value }) => ({ date: value })),
    Match.orElse((value) => value),
);

const ShownValue = Schema.Union([InterfaceElement.Scalar, InterfaceElement.AttributeValue]).pipe(Schema.decodeTo(InterfaceElement.AttributeValue, { decode: encodeOnly, encode: SchemaGetter.transform(flattenScalar) }));

type ShownElement = { readonly [Tag in keyof typeof HIDDEN]: Omit<(typeof InterfaceElement.cases)[Tag]['Type'], (typeof HIDDEN)[Tag][number] | 'children'> & { readonly children: readonly ShownElement[] } }[keyof typeof HIDDEN];
const ShownElement: Schema.Codec<ShownElement, Schema.Json> = omitDefault(Schema.Array(Schema.suspend((): Schema.Codec<ShownElement, Schema.Json> => ShownElement)), []).pipe((children) =>
    Schema.Union([
        Schema.Struct({ ...Struct.omit(InterfaceElement.cases.container.fields, ['children', ...HIDDEN.container]), _tag: Schema.tagDefaultOmit(InterfaceElement.cases.container.fields._tag.schema.literal), children }),
        Schema.Struct({ ...Struct.omit(InterfaceElement.cases.control.fields, ['children', ...HIDDEN.control]), _tag: Schema.tagDefaultOmit(InterfaceElement.cases.control.fields._tag.schema.literal), label: Schema.optionalKey(Label), value: Schema.optionalKey(ShownValue), children }),
        Schema.Struct({ ...Struct.omit(InterfaceElement.cases.option.fields, ['children', ...HIDDEN.option]), _tag: Schema.tagDefaultOmit(InterfaceElement.cases.option.fields._tag.schema.literal), children }),
    ]),
);

const ShownTree = InterfaceTree.mapFields(Struct.assign({ elements: omitDefault(Schema.Array(ShownElement), []) }));
const tree = ShownTree.pipe(Schema.revealCodec, Schema.optionalKey);
const Pasteboard = Action.Pasteboard.mapFields(({ content, ...fields }) => ({ ...Struct.omit(fields, ['locator']), content: Schema.optionalKey(Schema.Union(Record.values(Struct.evolve(content.schema.cases, { image: (image) => image.mapFields(Struct.omit(['data'])) })))) }));
const ListedInstance = Instance.mapFields(Struct.omit(['usage', 'powerAssertions', 'referenceScope']));
const RememberedItem = Schema.Struct({ ref: InterfaceElement.Ref, kind: Schema.Union([InterfaceMap.Entry.fields.container.fields.kind, InterfaceMap.Entry.fields.controls.value.fields.kind]), label: Schema.optionalKey(Schema.String), value: Schema.optionalKey(InterfaceElement.Scalar) });
const LogRecord = LogFile.Line.mapFields(Struct.omit(['severity_number', 'trace_flags', 'resource']));
const decodeRecord = Schema.decodeOption(Schema.fromJsonString(LogRecord));
const LogLine = Schema.Union([LogRecord, Schema.String]).pipe(Schema.decodeTo(Schema.String, { decode: encodeOnly, encode: SchemaGetter.transform((line: string) => Option.getOrElse(decodeRecord(line), () => line)) }));

// --- [TOOLS]

const toolOptions = { failure: Schema.ErrorInstance(), dependencies: [Handle] };
const timeout = (description: string) => Schema.optionalKey(AutomationRpcs.Timeout.pipe(Schema.annotateEncoded({ description })));
const isIdentified = Schema.is(ViewSubject.pick(['document', 'object']));
const isObject = Schema.is(ViewSubject.pick(['object']));
const isRectangle = Schema.is(Rectangle);
const refusals = (issues: Record.ReadonlyRecord<string, string | false>) => Record.toEntries(issues).flatMap(([field, issue]) => (issue === false ? [] : [{ path: [field], issue }]));

const { still, recording } = Capture.fields.mode.cases;
const RecordingOptions = recording.mapFields(Struct.omit(['_tag', 'duration', 'keyFrameLimit', 'movie']));

const parameters = (subjects: Schema.Literals<readonly (typeof ViewSubject.literals)[number][]>) => {
    const identified = subjects.literals.filter(isIdentified);
    const objects = identified.some(isObject);
    const choices = DISJUNCTION.format(identified.map((each) => `of:"${each}"`));
    return Schema.Struct({
        of: Schema.optionalKey(
            Schema.Union([subjects, InterfaceQuery.fields.root.schema.cases.window, ActionTarget, Rectangle]).annotate({
                description: `front when absent, all for every target window or the whole screen without a target, ${DISJUNCTION.format(identified)} by id, window root or number, inspect reference, label path, or rectangle [x, y, width, height]`,
            }),
        ),
        in: Schema.optionalKey(WindowTarget),
        space: Space,
        id: Schema.optionalKey(Schema.String.annotate({ description: identified.map((each) => IDENTIFIED_BY[each]).join(', or ') })),
        annotations: Schema.optionalKey(Schema.Union([Schema.Boolean, still.fields.annotationStyle.schema]).annotate({ description: 'Draws control frames and references. Pass true for defaults or set sRGB colors, font size, line width and horizontal padding in points.' })),
        names: Schema.optionalKey(
            Schema.Union([Schema.Boolean, still.fields.labelPolicy.schema]).annotate({
                description: 'Names unlabeled controls from their image on this Mac. Pass true for defaults or set crop margin in points, concurrency, word limit and instructions. Custom instructions replace the default prompt with its word limit.',
            }),
        ),
        text: still.fields.text.annotate({ description: 'Reads on-screen text with clickable coordinates' }),
        duration: Schema.optionalKey(recording.fields.duration.pipe(Schema.annotateEncoded({ description: 'Milliseconds of recording, returned as key frames' }))),
        keyFrameLimit: Schema.optionalKey(recording.fields.keyFrameLimit.annotate({ description: 'Maximum key frames, 1 the last state' })),
        ...RecordingOptions.fields,
        movie: Schema.optionalKey(FileLocation.pipe(Schema.annotateEncoded({ description: 'Path the recording is also written to, .mov or .mp4' }))),
    }).check(
        Schema.makeFilter((input) => {
            const { of, id, annotations = false, names = false, text = false, duration } = input;
            const capture = { annotations, names, text };
            return refusals({
                ...Record.map(capture, (requested) => requested !== false && isObject(of) && 'not taken with of:"object"'),
                duration: duration !== undefined && (Object.values(capture).some(Boolean) || isObject(of)) && `not taken with ${DISJUNCTION.format([...Struct.keys(capture), ...(objects ? ['of:"object"'] : [])])}`,
                ...(duration === undefined &&
                    Struct.Record(
                        Struct.keys(recording.fields).filter((field) => field in input),
                        'takes duration',
                    )),
                id: isIdentified(of) === (id === undefined) && `${id === undefined ? 'required with' : 'takes'} ${choices}`,
                ...Record.map({ in: input.in, space: input.space }, (value) => value !== undefined && !isRectangle(of) && 'takes a rectangle in of'),
            });
        }),
    );
};

const applications = Tool.make('applications', {
    description: 'Lists running applications or describes one, opens one behind as target of later calls, or closes one or every one this handle opened',
    parameters: Schema.Struct({
        action: Schema.optionalKey(Schema.Literals(['list', 'open', 'close']).annotate({ description: 'list when absent' })),
        application: Schema.optionalKey(Schema.String.annotate({ description: 'Name, bundle identifier, bundle path, or printed instance ID. An ID targets only that process. If it exited, open fails unless new is true.' })),
        installed: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Names every installed application' })),
        documents: Schema.optionalKey(Schema.Array(ApplicationCatalog.Location).annotate({ description: 'Absolute paths or URLs to open, in their default application where none is named; list shows openers' })),
        arguments: Schema.optionalKey(Schema.Array(Schema.String).annotate({ description: 'Process arguments of a new instance' })),
        environment: Schema.optionalKey(Schema.Record(Schema.String, Schema.String).annotate({ description: 'Environment variables of a new instance' })),
        new: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Opens an instance beside running ones' })),
        activate: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Brings the application in front, which steps and views work without' })),
        presentation: Schema.optionalKey(AutomationRpcs.LaunchPresentation.annotate({ description: 'Launch options for visibility, printing, prompts, recent items, universal links and state restoration' })),
        openParameters: Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.Boolean, Schema.Finite, Schema.String])).annotate({ description: 'Open command parameters a described application lists' })),
        within: timeout('Maximum milliseconds to wait for launch and document delivery'),
        quitMode: Schema.optionalKey(Instance.QuitMode.annotate({ description: 'Unsaved documents at close, asking when absent, forcing kills the process' })),
        wait: timeout('Maximum milliseconds close waits before it answers with the application still running, 30000 when absent'),
    }).check(
        Schema.makeFilter(({ action = 'list', ...request }) => {
            const { reads } = REQUESTS[action === 'list' && request.application !== undefined ? 'describe' : action];
            const ignored = Struct.keys(request).filter((field) => request[field] !== false && !Array.contains<string>(reads, field));
            const readersOf = (field: string) => Record.values(REQUESTS).flatMap((each) => (Array.contains<string>(each.reads, field) ? [each.by] : []));
            return [...ignored.map((field) => ({ path: [field], issue: `takes ${DISJUNCTION.format(readersOf(field))}` })), ...refusals({ application: action === 'open' && request.application === undefined && Array.isReadonlyArrayEmpty(request.documents ?? []) && 'required without documents' })];
        }),
    ),
    success: Schema.Struct({
        target: Schema.optionalKey(Instance.fields.instance),
        applications: Schema.Struct({ ...Struct.pick(ApplicationCatalog.Application.fields, ['name', 'url', 'drivenBy']), instances: Schema.Array(ListedInstance.mapFields(Struct.omit(['url', 'name']))), opens: omitDefault(Schema.Array(Schema.URL), [], { decode: 'absent' }) }).pipe(Schema.Array, Schema.optionalKey),
        installed: Schema.optionalKey(Schema.Union([Schema.Natural, Schema.Array(Schema.String)])),
        installation: Schema.optionalKey(ApplicationCatalog.Application.mapFields(Struct.omit(['unreadable']))),
        openParameters: Schema.optionalKey(Installation.ScriptingDictionary.fields.command.value.fields.parameters),
        maps: omitDefault(Schema.Record(Schema.String, InterfaceMap.Coverage), {}, { decode: 'absent' }),
        instances: ListedInstance.pipe(Schema.Array, Schema.optionalKey),
        launched: omitDefault(Schema.Struct({ created: omitDefault(Schema.Boolean, false), replacedOnDisk: omitDefault(Schema.Boolean, false), reply: Schema.optionalKey(Schema.Json), failed: omitDefault(Schema.Array(AutomationError.Json), []), otherAgents: omitDefault(Schema.Natural, 0) }), {}, { decode: 'absent' }),
        activation: Schema.optionalKey(AutomationError.Result(Instance.ActivationState)),
        tree,
        quit: Schema.Struct({ instance: ListedInstance, outcome: AutomationError.Result(Schema.Struct({ released: Schema.optionalKey(AutomationError.Json) })) }).pipe(Schema.Array, Schema.optionalKey),
        unreadable: omitDefault(Schema.Array(AutomationError.Thrown), [], { decode: 'absent' }),
        ...hostState,
    }),
    ...toolOptions,
})
    .annotateMerge(Context.make(Tool.Destructive, true).pipe(Context.add(Tool.Idempotent, false), Context.add(Tool.OpenWorld, false), Context.add(Annotations.AlwaysLoad, true)))
    .annotate(Annotations.Instructions, ['Start with applications, open sets the target of later calls.', 'Results open with events, dialogs, hangs, and exits of attached applications since the last call.']);

const view = Tool.make('view', {
    description: 'Shows windows, elements, documents, or rectangles as images or key frames. Use the returned image ID for pixel coordinates.',
    parameters: parameters(ViewSubject),
    success: Schema.Struct({
        captures: omitDefault(Schema.Array(Capture.Outcome.mapFields(Struct.assign({ instance: Schema.optionalKey(Instance.fields.instance), frames: Schema.Array(AutomationError.Result(ShownImage)), movie: Schema.optionalKey(Schema.URL) }))), []),
        elements: omitDefault(Schema.Array(ShownElement), [], { decode: 'absent' }),
        unreadable: omitDefault(Schema.Array(AutomationError.Thrown), [], { decode: 'absent' }),
        object: Schema.optionalKey(Schema.Struct({ title: Schema.String, ...Struct.pick(ShownImage.fields, ['width', 'height']) })),
        ...hostState,
    }),
    ...toolOptions,
}).annotateMerge(Context.make(Tool.Destructive, false).pipe(Context.add(Annotations.AlwaysLoad, true)));

const InspectParameters = Schema.Struct({
    diagnostics: AutomationRpcs.Diagnostics.payloadSchema
        .mapFields(({ since, limit, find }) => ({
            application: Schema.optionalKey(Schema.String.annotate({ description: 'Name or instance ID, including an exited process. Omit for this server.' })),
            since: Schema.optionalKey(since.schema.pipe(Schema.annotateEncoded({ description: 'Milliseconds back, at most to instance launch' }))),
            limit: Schema.optionalKey(limit.annotate({ description: 'Maximum entries of each kind' })),
            find: find.annotate({ description: 'Text in log lines and entries, ignoring case' }),
        }))
        .pipe(Schema.optionalKey)
        .annotate({ description: 'Use alone for logs, crash reports and hang samples. Works without a selected target.' }),
    in: Schema.optionalKey(
        Schema.Union([ActionTarget, InterfaceQuery.fields.root.schema.cases.window, InterfaceQuery.fields.root.schema.cases.focused]).annotate({
            description: 'Use a session reference, focused root or window root for native inspection. Numbers and paths select controls or open a semantic container without inspection. With at, name the window by number, path or window root.',
        }),
    ),
    at: Schema.optionalKey(InterfaceElement.Point.annotate({ description: 'Point [x, y] to hit test. Access depends on what the application exposes through macOS Accessibility.' })),
    space: Space,
    find: Schema.optionalKey(Schema.String.annotate({ description: 'Text of labels, values, and help' })),
    kind: Schema.optionalKey(InterfaceElement.cases.control.fields.kind.annotate({ description: 'Works with or without find' })),
    unopened: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Lists openers of menus, dialogs, or options never seen open' })),
    from: Schema.optionalKey(InterfaceTree.Scope.cases.rows.fields.from.annotate({ description: 'First row of a collection read, 0 when absent' })),
    wait: Schema.Finite.check(Schema.isGreaterThan(0)).annotate({ description: 'Maximum milliseconds to wait for a change since the last read' }).pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.durationFromMillis), Schema.optionalKey),
    query: Schema.Struct(Struct.omit(InterfaceQuery.fields, ['root', 'inspection', 'parameterized']))
        .annotate({ description: 'Find native elements by role, subrole, identifier, label, value or matching.attributes keyed by AX name. Return attributes, requested details and writability on each match.' })
        .pipe(Schema.optionalKey),
    parameterized: InterfaceQuery.Parameterized.annotate({
        description: 'Read one advertised AX parameterized attribute. For attribute, pass its name and a scalar, element, base64 text marker, marker range or list. Text ranges use UTF-16 offsets with an exclusive end. Nested at uses the hit point’s space. Layout points and sizes use native units.',
    }).pipe(Schema.optionalKey),
    inspection: Schema.optionalKey(
        InterfaceQuery.fields.inspection.schema.annotate({
            description: 'Read a bounded AX hierarchy. For names alone use attributes: [], details: ["attributeNames"]. Omit attributes with allAttributes to read values. Set maxDepth to 0 for the root. Continue a root array with its nextOffset in arrayOffsets. XML metadata omits user text.',
        }),
    ),
});

const isSemanticRead = (input: typeof InspectParameters.Type): input is typeof InspectParameters.Type & { readonly in?: typeof ElementTarget.Type; readonly diagnostics?: never; readonly at?: never; readonly inspection?: never; readonly query?: never; readonly parameterized?: never } =>
    input.diagnostics === undefined && input.at === undefined && input.inspection === undefined && input.query === undefined && input.parameterized === undefined && !Predicate.isObjectKeyword(input.in);

const queryLocation = { ...Struct.pick(InterfaceQuery.Results.fields, ['visited', 'limits']), at: Schema.optionalKey(InterfaceElement.Point), window: Schema.optionalKey(InterfaceElement.WindowNumber) };

const inspect = Tool.make('inspect', {
    description: 'Read the target interface, search native controls, inspect a point or request process diagnostics.',
    parameters: InspectParameters.check(
        Schema.makeFilter((input) => {
            const { at, space, find, kind, unopened, from, wait, inspection, query, parameterized } = input;
            const native = input.diagnostics === undefined && !isSemanticRead(input);
            return refusals({
                diagnostics: input.diagnostics !== undefined && Struct.keys(input).length > 1 && 'use diagnostics alone',
                ...Record.map({ find, kind, unopened, wait }, (value) => native && value !== undefined && value !== false && 'requires a semantic read'),
                in: at !== undefined && Predicate.isObjectKeyword(input.in) && !InterfaceQuery.fields.root.schema.guards.window(input.in) && 'use a window number, path or window root with at',
                query: query !== undefined && (inspection !== undefined || parameterized !== undefined) && 'choose query, inspection or parameterized',
                parameterized: parameterized !== undefined && inspection !== undefined && 'choose parameterized or inspection',
                space: space !== undefined && at === undefined && !Predicate.hasProperty(parameterized, 'at') && 'takes a hit point or a screen point parameter',
                from: from !== undefined && (native || input.in === undefined) && 'requires a collection reference or path',
            });
        }),
    ),
    success: Schema.Struct({
        tree,
        diagnostics: AutomationRpcs.Diagnostics.successSchema
            .mapFields(
                Struct.evolve({
                    reports: () => omitDefault(Schema.Array(Instance.CrashReport), []),
                    samples: () => omitDefault(Schema.Array(Schema.URL), []),
                    logs: (logs) => Schema.Array(logs.value.mapFields(Struct.evolve({ text: () => LogLine })).pipe(Schema.encodeKeys({ text: 'entry' }))),
                    unreadable: () => omitDefault(Schema.Array(AutomationError.Thrown), []),
                }),
            )
            .pipe(Schema.optionalKey),
        inspection: InterfaceQuery.Results.fields.inspection.schema.mapFields((fields) => ({ ...Struct.omit(fields, ['xml']), ...queryLocation })).pipe(Schema.optionalKey),
        query: Schema.Struct({ ...Struct.pick(InterfaceQuery.Results.fields, ['matches']), ...queryLocation }).pipe(Schema.optionalKey),
        parameterized: InterfaceQuery.Results.fields.parameterized.schema.mapFields(Struct.assign(queryLocation)).pipe(Schema.optionalKey),
        items: ShownElement.pipe(Schema.Array, Schema.optionalKey),
        remembered: Schema.optionalKey(Schema.Record(Schema.String, Schema.Array(RememberedItem)).annotate({ description: 'Items no read shows, under the path of their container; act and view take each ref' })),
        next: Schema.optionalKey(Schema.Struct({ in: InterfaceElement.Ref, from: InterfaceTree.Scope.cases.rows.fields.from })),
        event: Schema.optionalKey(InstanceEvent.fields.change),
        partialCollections: omitDefault(Schema.Array(Schema.Struct({ ref: InterfaceElement.Ref, total: Schema.Natural, read: AutomationError.Result(Schema.Natural) })), [], { decode: 'absent' }),
        cursorTools: omitDefault(Schema.Array(Schema.String), [], { decode: 'absent' }),
        ...hostState,
    }),
    ...toolOptions,
}).annotateMerge(
    Context.make(Tool.Destructive, false).pipe(
        Context.add(Annotations.AlwaysLoad, true),
        Context.add(Annotations.Instructions, [
            'Use inspect with find or kind first. A label path can open menus. For a missing control, use at on a view image or query by AX role and identifier. Request actions and AXEnabled with the match. Pass its reference to act.at, view.of or inspect.in.',
            'Read limits and per-field failures before concluding a control is absent. After uncertain input inspect the changed value before retrying. For a hang or exit use inspect with diagnostics.application set to the instance ID.',
        ]),
    ),
);

const clipboard = Tool.make('clipboard', {
    description: 'Reads the clipboard (text, text with its HTML, files, or a picture shown as an image) with its reference. A press step at that reference copies what to holds.',
    success: Schema.Struct({ clipboard: Pasteboard.mapFields(Struct.assign({ ref: InterfaceElement.Ref })), ...hostState }),
    ...toolOptions,
}).annotate(Tool.Readonly, true);

const recoveries: readonly { readonly reasons: readonly Exclude<AutomationError['reason']['_tag'], 'cancelled' | 'ended' | 'foreign' | 'reported'>[]; readonly cause: string; readonly next: string }[] = [
    { reasons: ['notOpen', 'absent', 'undelivered'], cause: 'Element closed, left the interface, or took no input', next: inspect.name },
    { reasons: ['accessibilityResponse'], cause: 'The application returned incomplete or unsupported accessibility data', next: inspect.name },
    { reasons: ['noChangeSeen', 'unansweredMayHaveRun'], cause: 'Step may have run unseen', next: `${inspect.name} the affected value before retrying` },
    { reasons: ['outsideWindow'], cause: 'Point lies outside the window', next: `${view.name} of front` },
    { reasons: ['noBackingStore'], cause: 'Window is on another Space or on no active display', next: `${applications.name} open with activate` },
    { reasons: ['startsWindowDrag'], cause: 'Point lies on a draggable background or window edge', next: 'a press at a named control, or on the window frame with to' },
    { reasons: ['dropRefused'], cause: 'Target does not take what was dragged onto it', next: 'a drop elsewhere, or copy and paste' },
    { reasons: ['foregroundRequired'], cause: 'Menu bar of an application behind another, or AXRaise', next: 'act with observe foreground' },
    { reasons: ['hardwareButtonHeld'], cause: 'Person at the Mac holds a pointer button', next: 'the same step again' },
    { reasons: ['alreadyRunning'], cause: 'Application runs already, and arguments or environment reach it only at launch', next: `${applications.name} open with new` },
];

const act = Tool.make('act', {
    description: 'Runs target steps in order until failure, uncertainty without confirmation, or exit. Use at for a control, pointer for a gesture, text or key for typing. Read proof for the result, inputDelivery for event receipt and observationFailure for missing evidence.',
    parameters: Schema.Struct({
        steps: Schema.Array(Step).check(Schema.isMinLength(1)),
        through: Action.fields.through.annotate({ description: 'Last macOS route allowed for this call. Use window to allow targeted window input while excluding temporary focus.' }),
        record: Schema.optionalKey(Schema.Union([Schema.Boolean, RecordingOptions]).annotate({ description: 'Returns key frames of the run. Pass true for defaults or set a maximum frame rate and choose whether to show the cursor and mouse clicks.' })),
        movie: Schema.optionalKey(FileLocation.pipe(Schema.annotateEncoded({ description: 'Path the run is recorded to beside its key frames, .mov or .mp4, a recording begun at a later step taking its index as suffix' }))),
        observe: Action.fields.observe.annotate({ description: 'Requests diagnostics on failed or stalled runs, files written, the front for a step that needs its application there, pixel change, or pasteboard metadata. Choose pasteboardText to also request what was copied.' }),
    }),
    success: Schema.Struct({
        steps: Schema.Array(Schema.Struct({ index: Schema.Natural, opener: omitDefault(Schema.Boolean, false), outcome: Action.Outcome.fields.outcomes.value })),
        diagnosis: Action.Outcome.fields.diagnosis.schema.pipe(Schema.revealCodec, Schema.optionalKey),
        ...Struct.pick(Action.Outcome.fields, ['state', 'pasteboardChange']),
        released: omitDefault(Action.Outcome.fields.released, [], { decode: 'absent' }),
        written: Schema.URL.pipe(Schema.Array, Schema.optionalKey),
        pasteboard: Schema.optionalKey(AutomationError.Result(Pasteboard)),
        frames: omitDefault(Schema.Array(ShownImage), [], { decode: 'absent' }),
        unreadable: omitDefault(Schema.Array(AutomationError.Thrown).annotate({ description: 'Failures reading written files, recorded frames or controls, or storing routes after the run' }), [], { decode: 'absent' }),
        movies: omitDefault(Schema.Array(Schema.URL), [], { decode: 'absent' }),
        recordingGaps: omitDefault(Schema.Array(Schema.Struct({ steps: Schema.Array(Schema.Natural), reason: Schema.Literals(['linkedSource', 'noSource', 'noFrames']) })), [], { decode: 'absent' }),
        events: omitDefault(Schema.Array(InstanceEvent.fields.change), []),
        ...hostState,
    }),
    ...toolOptions,
}).annotateMerge(
    Context.make(Tool.Destructive, true).pipe(
        Context.add(Tool.OpenWorld, false),
        Context.add(Annotations.AlwaysLoad, true),
        Context.add(Annotations.Instructions, [
            `A failed step's reason names the next call: ${recoveries.map(({ reasons, next }) => `${DISJUNCTION.format(reasons)} -> ${next}`).join('; ')}.`,
            'Steps act on the target behind other applications, so open without activate and observe foreground only where a reason names it.',
        ]),
    ),
);

const executeScript = Tool.make('execute_script', {
    description: 'Runs code in the target and returns its result, or returns early at a prompt, hang, or exit',
    parameters: Schema.Struct({ code: Schema.String, within: timeout('Maximum milliseconds to wait for script discovery and execution') }),
    success: Schema.Struct({ result: Schema.OptionFromOptionalKey(Schema.Json), written: omitDefault(Action.WrittenFiles, [], { decode: 'absent' }), released: Schema.optionalKey(AutomationError.Thrown) }),
    ...toolOptions,
}).annotate(Tool.OpenWorld, false);

const toolkit: Toolkit.Toolkit<Toolkit.ToolsByName<[typeof applications, typeof view, typeof inspect, typeof clipboard, typeof act, typeof executeScript]>> = Toolkit.make(applications, view, inspect, clipboard, act, executeScript);

class AutomationTools extends toolkit {
    static readonly Limits = Context.Reference('@rasm/automation-tools/tools/Limits', {
        defaultValue: () => {
            const limits = { longestSide: 1568, keyFrames: 6, rows: 20, logEntries: 50 };
            return Object.freeze(limits);
        },
    });

    static readonly recoveries = recoveries;
    static readonly viewWithoutObjects = view.setParameters(parameters(ViewSubject.pick(['front', 'all', 'document'])));

    static readonly isRectangle = isRectangle;
    static readonly isSemanticRead = isSemanticRead;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { AutomationTools };
