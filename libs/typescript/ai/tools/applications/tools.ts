import { Report } from '@rasm/agent-report';
import { Action } from '@rasm/macos-automation/action';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog';
import { Instance } from '@rasm/macos-automation/application/instance';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Element } from '@rasm/macos-automation/element';
import { Handle, Handles } from '@rasm/mcp/server';
import { Context, Duration, Effect, Schema, SchemaTransformation, Struct } from 'effect';
import { Tool } from 'effect/ai';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FRAMES = 6;
const ROWS = 20;
const LIMIT = 50;

// --- [MODELS] --------------------------------------------------------------------------

const At = Schema.NonEmptyString.annotate({ description: 'Element reference (@a12) or label path joined by >' });
const Position = Schema.Union([At, Action.Input.fields.pointer]);
const seconds = (description: string) =>
    Schema.optionalKey(Schema.Finite.annotate({ description }).pipe(Schema.decodeTo(Action.Step.cases.hold.fields.hold, SchemaTransformation.transform({ decode: (given: number) => Duration.toMillis(Duration.seconds(given)), encode: (millis: number) => Duration.toSeconds(Duration.millis(millis)) }))));
const timing = {
    hold: seconds('Hold duration in seconds'),
    every: seconds('Seconds between repeated presses'),
    jitter: seconds('Random start jitter in seconds'),
    count: Action.Timing.count.annotate({ description: 'Repeat count (2 for double click)' }),
    edge: Action.Timing.edge.annotate({ description: 'Single edge to post (down or up)' }),
};
const bodies = {
    key: Action.Step.cases.key.mapFields(
        (fields) => ({
            ...Struct.omit(fields, ['from']),
            _tag: Schema.tagDefaultOmit(fields._tag.schema.literal),
            key: fields.key.annotate({ description: 'Character, key name, or virtual key code (mutually exclusive with text)' }),
            text: fields.text.annotate({ description: 'Text to type directly (mutually exclusive with key)' }),
            at: Schema.optionalKey(At.annotate({ description: 'Target element (defaults to key window)' })),
            ...timing,
        }),
        { unsafePreserveChecks: true },
    ),
    pointer: Action.Step.cases.pointer.mapFields(
        (fields) => ({
            ...Struct.omit(fields, ['from', 'windows']),
            _tag: Schema.tagDefaultOmit(fields._tag.schema.literal),
            pointer: Position.annotate({ description: 'Element or [x, y] image pixel (optional pressure 0..1, tiltX, tiltY -1..1)' }),
            path: Schema.optionalKey(Schema.Array(Position).annotate({ description: 'Drag, stroke, or hover path positions' })),
            button: fields.button.annotate({ description: 'Mouse button (default left, none to hover)' }),
            by: fields.by.annotate({ description: 'Scroll delta [horizontal, vertical]' }),
            unit: fields.unit.annotate({ description: 'Scroll unit (default pixel)' }),
            ...timing,
            in: Schema.optionalKey(At.annotate({ description: 'Window for pixel coordinates when multiple were viewed' })),
        }),
        { unsafePreserveChecks: true },
    ),
    press: Action.Step.cases.press.mapFields(
        (fields) => ({
            ...Struct.omit(fields, ['from']),
            _tag: Schema.tagDefaultOmit(fields._tag.schema.literal),
            at: At,
            action: fields.action.annotate({ description: 'Accessibility action (default press)' }),
            to: fields.to.annotate({ description: 'Value to set, option label, window frame, or clipboard text' }),
            range: fields.range.annotate({ description: 'Text range [location, length] or substring to select/replace' }),
        }),
        { unsafePreserveChecks: true },
    ),
    hold: Action.Step.cases.hold.mapFields((fields) => ({ _tag: Schema.tagDefaultOmit(fields._tag.schema.literal), modifiers: fields.modifiers.annotate({ description: 'Modifiers to hold' }), hold: timing.hold.schema })),
};
const Step = Schema.Union([bodies.key, bodies.pointer, bodies.press, bodies.hold]).pipe(Schema.toTaggedUnion('_tag'));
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
            ]).annotate({ description: `front (default), all, ${Report.format.list(named, 'disjunction')} (with id), element ref/path, or [x, y, w, h] pixel crop` }),
        ),
        in: Schema.optionalKey(At.annotate({ description: 'Window for pixel crop when multiple were viewed' })),
        id: Schema.optionalKey(Schema.String.annotate({ description: objects ? 'Document or object id' : 'Document id' })),
        annotations: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Overlay control frames and references' })),
        seconds: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 60, exclusiveMinimum: true })).annotate({ description: 'Record duration in seconds, returning key frames' })),
        frames: Capture.fields.mode.cases.recording.fields.keyFrameLimit.annotate({ description: 'Max recording key frames', default: FRAMES }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(FRAMES))),
        into: Schema.optionalKey(ApplicationCatalog.Location.check(Schema.makeFilter((url: URL) => url.protocol === 'file:', { expected: 'absolute file path or file URL' })).pipe(Schema.annotateEncoded({ description: 'Output movie path (.mov or .mp4)' }))),
    }).check(
        Schema.makeFilter(({ of, id, annotations = false, seconds: span, into }: { readonly of?: unknown; readonly id?: string; readonly annotations?: boolean; readonly seconds?: number; readonly into?: URL }) => [
            ...(span !== undefined && (annotations || of === 'object') ? [{ path: ['seconds'], issue: `not taken with ${Report.format.list(['annotations', ...(objects ? ['of:"object"'] : [])], 'disjunction')}` }] : []),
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
    description: 'Lists, opens, or closes macOS applications. open launches or targets an application for later calls; close quits one or all handle-opened apps.',
    parameters: Schema.Struct({
        action: Schema.optionalKey(Schema.Literals(['list', 'open', 'close']).annotate({ description: 'Action (default list)' })),
        application: Schema.optionalKey(Schema.String.annotate({ description: 'Application name, bundle id, or bundle path' })),
        installed: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Include all installed application names' })),
        documents: Schema.optionalKey(Schema.Array(ApplicationCatalog.Location).annotate({ description: 'File paths/URLs to open or match openers for' })),
        arguments: Schema.optionalKey(Schema.Array(Schema.String).annotate({ description: 'Launch arguments for a new instance' })),
        environment: Schema.optionalKey(Schema.Record(Schema.String, Schema.String).annotate({ description: 'Environment variables for a new instance' })),
        new: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Launch a separate instance' })),
        activate: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Bring application to foreground' })),
        opening: Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.Boolean, Schema.Finite, Schema.String])).annotate({ description: 'Open command parameters' })),
        mode: Schema.optionalKey(Instance.QuitMode.annotate({ description: 'Quit behavior for unsaved documents (default asking)' })),
        wait: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0)).annotate({ description: 'Max seconds to wait for quit' })),
    }),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Handle],
})
    .annotateMerge(Context.make(Tool.Destructive, true).pipe(Context.add(Tool.Idempotent, false), Context.add(Tool.OpenWorld, false)))
    .annotate(Handles.Instructions, ['Start with applications: list running apps or open one to set the target.', 'Results prepend recent events, prompts, hangs, and exits for attached apps.']);
const view = Tool.make('view', {
    description: 'Captures images or key-frame recordings of windows, elements, documents, or pixel crops. Act pixel coordinates reference the last whole window image.',
    parameters: parameters(Shown.pick(['front', 'all', 'document'])),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Handle],
}).annotate(Tool.Destructive, false);
const inspect = Tool.make('inspect', {
    description: 'Reads the target UI tree as an outline with references for act/view, or searches live and remembered interface map items.',
    parameters: Schema.Struct({
        in: Schema.optionalKey(Schema.Union([Clipboard, At]).annotate({ description: `Scope ref/path (menu, collection ${ROWS} rows, text runs, control details, or clipboard)` })),
        find: Schema.optionalKey(Schema.String.annotate({ description: 'Search text across labels, values, and help' })),
        kind: Schema.optionalKey(Element.cases.control.fields.kind.annotate({ description: 'Filter by control kind' })),
        unopened: Schema.optionalKey(Schema.Boolean.annotate({ description: 'List controls whose menu/dialog/options were never seen open' })),
        after: Schema.optionalKey(At.annotate({ description: 'Resume listing after this reference' })),
        wait: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 60, exclusiveMinimum: true })).annotate({ description: 'Max seconds to wait for a change' })),
    }),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Handle],
}).annotateMerge(Context.make(Tool.Readonly, true).pipe(Context.add(Handles.Instructions, ['Use inspect find to search remembered menus/dialogs before opening them; act accepts printed paths directly.'])));
const act = Tool.make('act', {
    description: 'Runs ordered interaction steps (press/set, key/text, pointer, or modifier hold) on the target, stopping at the first failure.',
    parameters: Schema.Struct({
        steps: Schema.Array(Step).check(Schema.isMinLength(1)),
        record: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Record key frames while steps run' })),
    }),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Handle],
}).annotateMerge(Context.make(Tool.Destructive, true).pipe(Context.add(Tool.OpenWorld, false)));
const executeScript = Tool.make('execute_script', {
    description: 'Runs script code in the target and returns its result; prompts, hangs, or exits return early.',
    parameters: Schema.Struct({ code: Schema.String.annotate({ description: 'Script source to execute' }) }),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Handle],
}).annotate(Tool.OpenWorld, false);
const diagnostics = Tool.make('diagnostics', {
    description: 'Reads newest server logs, or for an application its crash/hang reports, samples, and unified log entries.',
    parameters: Schema.Struct({
        application: Schema.optionalKey(Schema.String.annotate({ description: 'Application name/id/path (defaults to server logs)' })),
        since: AutomationClient.Diagnostics.fields.since.annotate({ description: 'Lookback seconds (defaults to instance launch)' }),
        limit: AutomationClient.Diagnostics.fields.limit.annotate({ description: 'Max entries per category', default: LIMIT }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(LIMIT))),
        find: AutomationClient.Diagnostics.fields.find.annotate({ description: 'Case-insensitive text filter' }),
    }),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Handle],
}).annotate(Tool.Readonly, true);
const Tools = { applications, view, rendering: view.setParameters(parameters(Shown)), inspect, act, execute_script: executeScript, diagnostics, frames: FRAMES, rows: ROWS } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tools };
