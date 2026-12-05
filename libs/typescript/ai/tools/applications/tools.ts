import { Report } from '@rasm/agent-report';
import { Action } from '@rasm/macos-automation/action';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog';
import { Instance } from '@rasm/macos-automation/application/instance';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Element } from '@rasm/macos-automation/element';
import { Server } from '@rasm/mcp/server';
import { Array, Context, Duration, Effect, Schema, SchemaGetter, SchemaTransformation, Struct } from 'effect';
import { Tool } from 'effect/ai';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FRAMES = 6;
const ROWS = 20;
const LIMIT = 50;

// --- [MODELS] --------------------------------------------------------------------------

const At = Schema.NonEmptyString.annotate({ description: 'Reference (@a12) or label path (File > Export)' });
const Sample = Schema.Array(Schema.Finite)
    .check(Schema.isMinLength(2), Schema.isMaxLength(5))
    .pipe(Schema.refine(Schema.is(Action.Input.fields.pointer), { expected: '[x, y], [x, y, pressure], or [x, y, pressure, tiltX, tiltY]' }));
const Key = Schema.Union([Schema.String, Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 65_535 }))]).pipe(Schema.decodeTo(Element.Shortcut.fields.key, { decode: SchemaGetter.passthrough(), encode: SchemaGetter.passthrough() }));
const HoldModifiers = Schema.Array(Element.Modifier).check(Schema.isMinLength(1)).pipe(Schema.refine(Array.isReadonlyArrayNonEmpty));
const Position = Schema.Union([At, Sample]);
const seconds = (description: string) =>
    Schema.optionalKey(Schema.Finite.annotate({ description }).pipe(Schema.decodeTo(Action.Step.cases.hold.fields.hold, SchemaTransformation.transform({ decode: (given: number) => Duration.toMillis(Duration.seconds(given)), encode: (millis: number) => Duration.toSeconds(Duration.millis(millis)) }))));
const timing = {
    hold: seconds('Seconds from down to up'),
    every: seconds('Seconds between press starts'),
    jitter: seconds('Seconds each start varies by, with every'),
    count: Action.Timing.count.annotate({ description: 'Presses, 2 a double click' }),
    edge: Action.Timing.edge.annotate({ description: 'Posts that edge alone' }),
};
const untagged = <Tag extends string, Wire extends Schema.Struct<Schema.Struct.Fields>, Target extends Schema.Struct<Schema.Struct.Fields>>(tag: Tag, wire: Wire, target: Target) =>
    wire.pipe(
        Schema.decodeTo(Schema.toType(target), {
            decode: SchemaGetter.transform((fields: Wire['Type']) => ({ _tag: tag, ...fields })),
            encode: SchemaGetter.transform((fields: Target['Type']) => Struct.omit(fields as Record<string, unknown>, ['_tag']) as Wire['Type']),
        }),
    );
const keyFields = Action.Step.cases.key.fields;
const pointerFields = Action.Step.cases.pointer.fields;
const pressFields = Action.Step.cases.press.fields;
const bodies = {
    key: untagged(
        'key',
        Schema.Struct({
            key: Schema.optionalKey(Key).annotate({ description: 'Character, key name (return, tab, escape, left, f1-f19, ...), or virtual key code' }),
            text: keyFields.text.annotate({ description: 'Typed in place of key' }),
            modifiers: keyFields.modifiers,
            at: Schema.optionalKey(At.annotate({ description: 'Element typed into, key window when absent' })),
            ...timing,
        }),
        Action.Step.cases.key.mapFields((fields) => ({ ...Struct.omit(fields, ['from']), at: Schema.optionalKey(At) }), { unsafePreserveChecks: true }),
    ),
    pointer: untagged(
        'pointer',
        Schema.Struct({
            pointer: Position.annotate({ description: 'Element, or window image pixel [x, y, pen pressure, tilt x, tilt y]' }),
            path: Position.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Positions moved through after pointer' }),
            button: pointerFields.button.annotate({ description: 'left when absent, none hovers' }),
            by: pointerFields.by.annotate({ description: 'Scroll distance [horizontal, vertical]' }),
            unit: pointerFields.unit.annotate({ description: 'pixel when absent' }),
            modifiers: pointerFields.modifiers,
            ...timing,
            in: Schema.optionalKey(At.annotate({ description: 'Window of the pixels, among several viewed' })),
        }),
        Action.Step.cases.pointer.mapFields((fields) => ({ ...Struct.omit(fields, ['from', 'windows']), pointer: Position, path: Position.pipe(Schema.Array, Schema.optionalKey), in: Schema.optionalKey(At) }), { unsafePreserveChecks: true }),
    ),
    press: untagged(
        'press',
        Schema.Struct({
            at: At,
            action: pressFields.action.annotate({ description: 'Accessibility action inspect prints, press when absent' }),
            to: pressFields.to.annotate({ description: 'Value set, dates in ISO 8601, choices by option label, window frames as [[x, y], [width, height]]; text on the clipboard reference copies it' }),
            range: pressFields.range.annotate({ description: 'Text selected, or replaced by to, as [location, length] or itself' }),
        }),
        Action.Step.cases.press.mapFields((fields) => ({ ...Struct.omit(fields, ['from']), at: At }), { unsafePreserveChecks: true }),
    ),
    hold: untagged('hold', Schema.Struct({ modifiers: HoldModifiers, hold: timing.hold.schema }), Action.Step.cases.hold),
};
const Step = Schema.Union([bodies.key, bodies.pointer, bodies.press, bodies.hold]);
const Shown = Schema.Literals(['front', 'all', 'document', 'object']);
const Clipboard = Schema.Literal('clipboard');
const parameters = <Shown extends Schema.Literals<readonly string[]>>(shown: Shown) => {
    const objects = shown.literals.includes('object');
    const named = objects ? ['document', 'object'] : ['document'];
    return Schema.Struct({
        of: Schema.optionalKey(
            Schema.Union([
                shown,
                At,
                Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]).check(Schema.makeFilter(([x, y, wide, high]: readonly [number, number, number, number]) => x >= 0 && y >= 0 && wide > 0 && high > 0, { expected: 'rectangle [x, y, width, height] with positive size' })),
            ]).annotate({ description: `front when absent, ${Report.format.list(named, 'disjunction')} by id, or rectangle [x, y, width, height] of window image pixels` }),
        ),
        in: Schema.optionalKey(At.annotate({ description: 'Window of the rectangle, among several viewed' })),
        id: Schema.optionalKey(Schema.String.annotate({ description: objects ? 'Document URL a result prints, or object specifier' : 'Document URL a result prints' })),
        annotations: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Draws the frame and reference of each control' })),
        text: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Reads on-screen text with clickable coordinates; automatic on opaque windows' })),
        seconds: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 60, exclusiveMinimum: true })).annotate({ description: 'Recording length, returned as key frames' })),
        frames: Capture.fields.mode.cases.recording.fields.keyFrameLimit.annotate({ description: 'Most key frames, 1 the last state', default: FRAMES }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(FRAMES))),
        into: Schema.optionalKey(ApplicationCatalog.Location.check(Schema.makeFilter((url: URL) => url.protocol === 'file:', { expected: 'absolute file path or file URL' })).pipe(Schema.annotateEncoded({ description: 'Path the recording is also written to, .mov or .mp4' }))),
    }).check(
        Schema.makeFilter(({ of, id, annotations = false, text = false, seconds: span, into }: { readonly of?: unknown; readonly id?: string; readonly annotations?: boolean; readonly text?: boolean; readonly seconds?: number; readonly into?: URL }) => [
            ...(span !== undefined && (annotations || text || of === 'object') ? [{ path: ['seconds'], issue: `not taken with ${Report.format.list(['annotations', 'text', ...(objects ? ['of:"object"'] : [])], 'disjunction')}` }] : []),
            ...(into !== undefined && span === undefined ? [{ path: ['into'], issue: 'takes seconds' }] : []),
            ...(id === undefined && (of === 'document' || of === 'object')
                ? [
                      {
                          path: ['id'],
                          issue: `required with ${Report.format.list(
                              named.map((each) => `of:"${each}"`),
                              'disjunction',
                          )}`,
                      },
                  ]
                : []),
        ]),
    );
};
const applications = Tool.make('applications', {
    description: 'Lists running applications or describes one, opens one behind as target of later calls, or closes one or every one this handle opened',
    parameters: Schema.Struct({
        action: Schema.optionalKey(Schema.Literals(['list', 'open', 'close']).annotate({ description: 'list when absent' })),
        application: Schema.optionalKey(Schema.String.annotate({ description: 'Name, bundle identifier, or bundle path' })),
        installed: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Names every installed application' })),
        documents: Schema.optionalKey(Schema.Array(ApplicationCatalog.Location).annotate({ description: 'Absolute paths or URLs to open, in their default application where none is named; list shows openers' })),
        arguments: Schema.optionalKey(Schema.Array(Schema.String).annotate({ description: 'Process arguments of a new instance' })),
        environment: Schema.optionalKey(Schema.Record(Schema.String, Schema.String).annotate({ description: 'Environment variables of a new instance' })),
        new: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Opens an instance beside running ones' })),
        activate: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Brings the application in front' })),
        opening: Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.Boolean, Schema.Finite, Schema.String])).annotate({ description: 'Open command parameters a described application lists' })),
        mode: Schema.optionalKey(Instance.QuitMode.annotate({ description: 'Unsaved documents at close, asking when absent, forcing kills the process' })),
        wait: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0)).annotate({ description: 'Most seconds close waits' })),
    }),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Server.Handle],
})
    .annotateMerge(Context.make(Tool.Destructive, true).pipe(Context.add(Tool.Idempotent, false), Context.add(Tool.OpenWorld, false)))
    .annotate(Server.Instructions, ['Start with applications, open sets the target of later calls.', 'Results open with events, dialogs, hangs, and exits of attached applications since the last call.']);
const view = Tool.make('view', {
    description: 'Shows windows, elements, documents, or pixel rectangles as images or key frames; act points count pixels of the last whole window image',
    parameters: parameters(Shown.pick(['front', 'all', 'document'])),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Server.Handle],
}).annotate(Tool.Destructive, false);
const inspect = Tool.make('inspect', {
    description: 'Reads the target interface as an outline with references act and view take, or searches its shown and remembered items',
    parameters: Schema.Struct({
        in: Schema.optionalKey(Schema.Union([Clipboard, At]).annotate({ description: `Container or control read in full: menu items, ${ROWS} rows of a collection, text runs, control actions` })),
        find: Schema.optionalKey(Schema.String.annotate({ description: 'Text of labels, values, and help' })),
        kind: Schema.optionalKey(Element.cases.control.fields.kind.annotate({ description: 'Works with or without find' })),
        unopened: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Lists openers of menus, dialogs, or options never seen open' })),
        after: Schema.optionalKey(At.annotate({ description: 'Reference a cut listing continues after' })),
        wait: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 60, exclusiveMinimum: true })).annotate({ description: 'Most seconds to wait for a change since the last read' })),
    }),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Server.Handle],
}).annotateMerge(Context.make(Tool.Readonly, true).pipe(Context.add(Server.Instructions, ['Search with inspect find before opening a menu or dialog, act takes the paths it prints.'])));
const act = Tool.make('act', {
    description: 'Runs steps on the target in order and stops at the first failure; at alone presses its element',
    parameters: Schema.Struct({
        steps: Schema.Array(Step).check(Schema.isMinLength(1)),
        record: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Returns key frames of the run' })),
    }),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Server.Handle],
}).annotateMerge(Context.make(Tool.Destructive, true).pipe(Context.add(Tool.OpenWorld, false)));
const executeScript = Tool.make('execute_script', {
    description: 'Runs code in the target and returns its result, or returns early at a prompt, hang, or exit',
    parameters: Schema.Struct({ code: Schema.String }),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Server.Handle],
}).annotate(Tool.OpenWorld, false);
const diagnostics = Tool.make('diagnostics', {
    description: 'Reads newest log lines of this server, or of an application beside its crash and hang reports, samples, and unified log entries',
    parameters: Schema.Struct({
        application: Schema.optionalKey(Schema.String.annotate({ description: 'This server when absent' })),
        since: AutomationClient.Diagnostics.fields.since.annotate({ description: 'Seconds back, at most to instance launch' }),
        limit: AutomationClient.Diagnostics.fields.limit.annotate({ description: 'Most entries of each kind', default: LIMIT }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(LIMIT))),
        find: AutomationClient.Diagnostics.fields.find.annotate({ description: 'Text in log lines and entries, ignoring case' }),
    }),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Server.Handle],
}).annotate(Tool.Readonly, true);
const Tools = { applications, view, viewWithObject: view.setParameters(parameters(Shown)), inspect, act, execute_script: executeScript, diagnostics, Clipboard, frames: FRAMES, rows: ROWS } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tools };
