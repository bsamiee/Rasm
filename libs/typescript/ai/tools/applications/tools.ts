import { Report } from '@rasm/agent-report';
import { Act as Wire } from '@rasm/macos-automation/act';
import { Installed } from '@rasm/macos-automation/application/installed';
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

const At = Schema.NonEmptyString.annotate({
    description: 'Reference a result printed (@a12), path find prints for a remembered item (File > Export… > Units), or labels from the outer container in joined by > (New Document > Units), matched ignoring case, accents, and punctuation',
});
const Position = Schema.Union([At, Wire.Input.fields.pointer]);
const seconds = (description: string) =>
    Schema.optionalKey(Schema.Finite.annotate({ description }).pipe(Schema.decodeTo(Wire.Step.cases.hold.fields.hold, SchemaTransformation.transform({ decode: (given: number) => Duration.toMillis(Duration.seconds(given)), encode: (millis: number) => Duration.toSeconds(Duration.millis(millis)) }))));
const timing = {
    hold: seconds('Seconds from down to up, a drag or scroll spread across them'),
    every: seconds('Seconds from one press start to the next'),
    jitter: seconds('Seconds each press start varies by'),
    count: Wire.Step.cases.key.fields.count.annotate({ description: 'Presses, 2 a double click' }),
    edge: Wire.Step.cases.key.fields.edge.annotate({ description: 'The one edge posted, a later step posting the other' }),
};
const bodies = {
    key: Wire.Step.cases.key.mapFields(
        (fields) => ({
            ...Struct.omit(fields, ['from']),
            _tag: Schema.tagDefaultOmit(fields._tag.schema.literal),
            key: fields.key.annotate({ description: 'One character, a key name, or a virtual key code' }),
            at: Schema.optionalKey(At.annotate({ description: 'Element the key goes to, the key window when absent' })),
            ...timing,
        }),
        { unsafePreserveChecks: true },
    ),
    pointer: Wire.Step.cases.pointer.mapFields(
        (fields) => ({
            ...Struct.omit(fields, ['from', 'windows']),
            _tag: Schema.tagDefaultOmit(fields._tag.schema.literal),
            pointer: Position.annotate({ description: 'Element, or [x, y] in pixels of a window image view returned, pen pressure 0 to 1 and tilt x, y -1 to 1 following' }),
            path: Schema.optionalKey(Schema.Array(Position).annotate({ description: 'Positions moved through after the first: a drag, stroke, or hover path' })),
            button: fields.button.annotate({ description: 'left when absent, none hovers' }),
            by: fields.by.annotate({ description: 'Scroll distance [horizontal, vertical]' }),
            unit: fields.unit.annotate({ description: 'pixel when absent' }),
            ...timing,
            in: Schema.optionalKey(At.annotate({ description: 'Window whose image the points count pixels of, where view returned several' })),
        }),
        { unsafePreserveChecks: true },
    ),
    press: Wire.Step.cases.press.mapFields(
        (fields) => ({
            ...Struct.omit(fields, ['from']),
            _tag: Schema.tagDefaultOmit(fields._tag.schema.literal),
            at: At,
            action: fields.action.annotate({ description: 'Accessibility action as inspect prints it, default press when absent' }),
            to: fields.to.annotate({ description: 'Value set: toggle state, number, ISO 8601 date, text, option label, or window frame [[x, y], [width, height]]; text on the clipboard reference copies it' }),
            range: fields.range.annotate({ description: 'Text selected, [location, length] or the text itself, replaced where to is text' }),
        }),
        { unsafePreserveChecks: true },
    ),
    hold: Wire.Step.cases.hold.mapFields((fields) => ({ _tag: Schema.tagDefaultOmit(fields._tag.schema.literal), modifiers: fields.modifiers.annotate({ description: 'Modifiers held for hold, no key or pointer' }), hold: timing.hold.schema })),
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
                Schema.Tuple([Schema.Finite, Schema.Finite, Schema.Finite, Schema.Finite]).check(Schema.makeFilter(([x, y, wide, high]: readonly [number, number, number, number]) => x >= 0 && y >= 0 && wide > 0 && high > 0, { expected: 'a rectangle [x, y, width, height] from 0 with a width and height above 0' })),
            ]).annotate({
                description: `front when absent; all for every window, one off screen or covered shown from its backing store; ${Report.format.list(named, 'disjunction')} with id; a reference or path as inspect prints it, a status item shown unpressed and a menu item with an outline of its open menus; or a rectangle [x, y, width, height] in pixels of a window image, shown at screen resolution`,
            }),
        ),
        in: Schema.optionalKey(At.annotate({ description: 'Window whose image the rectangle counts pixels of, named where view returned images of more than one' })),
        id: Schema.optionalKey(Schema.String.annotate({ description: objects ? 'document: document a result names; object: id a script result gives the object' : 'Document a result names' })),
        marks: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Draw the frame and reference of each control on the image' })),
        seconds: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 60, exclusiveMinimum: true })).annotate({ description: 'Seconds to record, key frames returned in place of one image' })),
        frames: Capture.fields.mode.cases.recording.fields.keyFrameLimit.annotate({ description: 'Most key frames a recording returns: 1 the last state, 2 the first and last whole, more the states between cropped to their change', default: FRAMES }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(FRAMES))),
        into: Schema.optionalKey(Installed.Location.check(Schema.makeFilter((url: URL) => url.protocol === 'file:', { expected: 'an absolute file path or file URL' })).pipe(Schema.annotateEncoded({ description: 'Absolute path the recording is also written to as a movie, .mov or .mp4' }))),
    }).check(
        Schema.makeFilter(({ of, id, marks = false, seconds: span, into }: { readonly of?: unknown; readonly id?: string; readonly marks?: boolean; readonly seconds?: number; readonly into?: URL }) => [
            ...(span !== undefined && (marks || of === 'object') ? [{ path: ['seconds'], issue: `not taken with ${Report.format.list(['marks', ...(objects ? ['of:"object"'] : [])], 'disjunction')}` }] : []),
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
    description:
        'Lists running applications and the installed count, or one application in full with its interface map and instances. open launches an application behind or reopens its running instance, targets it for later calls, and returns its windows; close quits one application, or every application this handle opened. Every application a call names stays attached to the handle through relaunches and target changes, and reports its dialogs, hangs, and exits whatever launched it',
    parameters: Schema.Struct({
        action: Schema.optionalKey(Schema.Literals(['list', 'open', 'close']).annotate({ description: 'list when absent' })),
        application: Schema.optionalKey(Schema.String.annotate({ description: 'Listed name, bundle identifier, or bundle path' })),
        installed: Schema.optionalKey(Schema.Boolean.annotate({ description: 'List every installed application by name' })),
        documents: Schema.optionalKey(Schema.Array(Installed.Location).annotate({ description: 'Absolute file paths or URLs open passes to the application, or to their default application when none is named; list shows each application that opens them' })),
        arguments: Schema.optionalKey(Schema.Array(Schema.String).annotate({ description: 'Process arguments of a new instance' })),
        environment: Schema.optionalKey(Schema.Record(Schema.String, Schema.String).annotate({ description: 'Environment variables of a new instance' })),
        new: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Open an instance beside running ones' })),
        activate: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Bring the application in front and leave it there' })),
        opening: Schema.optionalKey(Schema.Record(Schema.String, Schema.Union([Schema.Boolean, Schema.Finite, Schema.String])).annotate({ description: 'Open command parameters, named as open takes lists them for the application' })),
        mode: Schema.optionalKey(Instance.QuitMode.annotate({ description: 'What close does with unsaved documents, asking when absent; forcing ends the process with no quit event' })),
        wait: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0)).annotate({ description: 'Seconds close waits for the quit at most' })),
    }),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Handle],
})
    .annotateMerge(Context.make(Tool.Destructive, true).pipe(Context.add(Tool.Idempotent, false), Context.add(Tool.OpenWorld, false)))
    .annotate(Handles.Instructions, ['Start with applications: list shows running applications, and open sets the target of later calls.', "Results open with target events since the last call and each attached application's dialogs and exits, and name the call answering a dialog or continuing a cut."]);
const view = Tool.make('view', {
    description:
        'Shows the target as images: front window, every window, one container or control, a document, or an enlarged pixel rectangle of a window image; with seconds, key frames of a recording, each naming the step or event before it. Image lines name their window and pixel size. Act points count pixels of the last whole window image, and crops, element views, failed views, and cropped key frames keep it in place; marks draws each reference a pointer step takes. Changed rectangles of key frames count pixels of the first key frame, and of shows one at screen resolution',
    parameters: parameters(Shown.pick(['front', 'all', 'document'])),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Handle],
}).annotate(Tool.Destructive, false);
const inspect = Tool.make('inspect', {
    description: 'Reads the target interface as an outline of containers and controls led by the references act and view take, and searches shown and remembered items of its interface map',
    parameters: Schema.Struct({
        in: Schema.optionalKey(
            Schema.Union([Clipboard, At]).annotate({
                description: `Container or control read alone, by reference or path: a menu item reads its menu, a multi ${ROWS} of its rows, a text control its style runs, any other control its value, range, frame, and actions; clipboard reads the clipboard, and every container reads when absent`,
            }),
        ),
        find: Schema.optionalKey(Schema.String.annotate({ description: 'Text searched in labels, values, and help of everything shown and remembered, or of in alone; each hit prints the reference or path act takes' })),
        kind: Schema.optionalKey(Element.cases.control.fields.kind.annotate({ description: 'Kind of control find keeps, or every control of that kind without find' })),
        unopened: Schema.optionalKey(Schema.Boolean.annotate({ description: 'true lists items with a menu, dialog, popover, or options the interface map never saw open' })),
        after: Schema.optionalKey(At.annotate({ description: 'Reference a more line names, continuing its list' })),
        wait: Schema.optionalKey(
            Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 60, exclusiveMinimum: true })).annotate({
                description: 'Most seconds to wait for a target change, with no wait after a change since the last read',
            }),
        ),
    }),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Handle],
}).annotateMerge(Context.make(Tool.Readonly, true).pipe(Context.add(Handles.Instructions, ['Containers read in an application join its interface map; search the map with inspect find before opening a menu or dialog, and act on a remembered hit by its printed path.'])));
const act = Tool.make('act', {
    description:
        'Runs steps on the target in order and stops at the first failure. A step is at (press an element, to sets its value, range selects its text), key, pointer (click, drag, hover, or scroll at an element or at a pixel of a window image view returned), or modifiers with hold. An element is a reference or label path as inspect prints it: pressing its opener first reaches one in a closed container, and one an earlier step opens resolves after the opening step. Results on one handle answer in call order',
    parameters: Schema.Struct({
        steps: Schema.Array(Step).check(Schema.isMinLength(1)),
        record: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Record the front window, else what the first step aims at, while the steps run, and return key frames' })),
    }),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Handle],
}).annotateMerge(Context.make(Tool.Destructive, true).pipe(Context.add(Tool.OpenWorld, false)));
const executeScript = Tool.make('execute_script', {
    description: "Runs code in the target and returns the script's value. A dialog, hang, or exit of the target returns the call early, and its outcome follows as a finished notice",
    parameters: Schema.Struct({ code: Schema.String.annotate({ description: 'Source the script runtime of the target runs' }) }),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Handle],
}).annotate(Tool.OpenWorld, false);
const diagnostics = Tool.make('diagnostics', {
    description: 'Reads diagnostics newest first: server log lines without application; with one, its crash, hang, and diagnostic reports, samples taken while unresponsive, and its own errors, faults, and lines in the unified log',
    parameters: Schema.Struct({
        application: Schema.optionalKey(Schema.String.annotate({ description: 'Application as applications lists it, the server itself when absent' })),
        since: AutomationClient.Diagnostics.fields.since.annotate({ description: 'Seconds back from now, else since the instance launched' }),
        limit: AutomationClient.Diagnostics.fields.limit.annotate({ description: 'Most reports, log lines, and unified log events returned', default: LIMIT }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(LIMIT))),
        find: AutomationClient.Diagnostics.fields.find.annotate({ description: 'Text a log line or unified log event holds, ignoring case, searched before the limit applies' }),
    }),
    success: Report.schema,
    failure: Schema.ErrorInstance(),
    dependencies: [Handle],
}).annotate(Tool.Readonly, true);
const Tools = { applications, view, rendering: view.setParameters(parameters(Shown)), inspect, act, execute_script: executeScript, diagnostics, frames: FRAMES, rows: ROWS } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tools };
