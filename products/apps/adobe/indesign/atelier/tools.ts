import { Adjust, Call, Change, FindChange, Inspect, Preflight } from '@rasm/indesign/requests/records';
import { RequestFailure } from '@rasm/uxp/requests';
import { Tool, Toolkit } from 'effect/ai';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Tools = Toolkit.make(
    Tool.make('read', {
        description: 'Reads an object view with named fields, or collection members with named fields. With no fields, a viewed object reads its collections, another object every field, and a member none. slice cuts members and style runs of text',
        parameters: Inspect,
        success: Inspect.Result,
        failure: RequestFailure,
    }).annotate(Tool.Readonly, true),
    Tool.make('change', { description: 'Writes object fields in one undo step. One refused field rolls back the step, and the failure names each refused field by path', parameters: Change, success: Change.Result, failure: RequestFailure }),
    Tool.make('call', { description: 'Calls an object or collection method (add, remove, place, exportFile) in one undo step. atelier://object-model/indesign/{name} lists its parameters', parameters: Call, success: Call.Result, failure: RequestFailure }),
    Tool.make('find_change', {
        description: 'Finds matches and, when change is given, changes each in one undo step, with preferences reset before and restored after. scope takes a document, story, text, or page item, the current document when absent. slice cuts listed matches',
        parameters: FindChange,
        success: FindChange.Result,
        failure: RequestFailure,
    }),
    Tool.make('adjust', { description: 'Adds kerning, tracking, baseline shift, or mark offsets in one undo step. Text defaults refuse kerning', parameters: Adjust, success: Adjust.Result, failure: RequestFailure }),
    Tool.make('preflight', {
        description: 'Reads preflight issues per document, every open one with live preflight on when document is absent. With no profile, finished live results return at once, else a run under the live or working profile waits for its end',
        parameters: Preflight,
        success: Preflight.Result,
        failure: RequestFailure,
    }).annotate(Tool.Readonly, true),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tools };
