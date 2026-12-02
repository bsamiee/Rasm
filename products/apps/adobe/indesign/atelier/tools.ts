import { Adjust, Call, Change, FindChange, Inspect, Preflight } from '@rasm/indesign/requests/records';
import { RequestFailure } from '@rasm/uxp/requests';
import { Tool, Toolkit } from 'effect/ai';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Tools = Toolkit.make(
    Tool.make('read', {
        description: 'Reads object fields and typed view, or collection members, target / reading the application, absent fields reading the collections of a viewed object or else every field, absent slice limit returning the rest. File fields read as paths',
        parameters: Inspect,
        success: Inspect.Result,
        failure: RequestFailure,
    }).annotate(Tool.Readonly, true),
    Tool.make('change', { description: 'Writes object fields in one undo step, failures name every refused field by path', parameters: Change, success: Change.Result, failure: RequestFailure }),
    Tool.make('call', { description: 'Calls object or collection method (add, remove, place, duplicate, move, save, close, exportFile) in one undo step, atelier://object-model/indesign/{name} lists its parameters', parameters: Call, success: Call.Result, failure: RequestFailure }),
    Tool.make('find_change', {
        description: 'Finds or changes matches in one undo step and restores search preferences, values take change forms, absent change finding alone, absent scope searching the current document, absent slice limit returning the rest',
        parameters: FindChange,
        success: FindChange.Result,
        failure: RequestFailure,
    }),
    Tool.make('adjust', { description: 'Adds kerning, tracking, baseline shift or mark offsets to target text in one undo step, target / adjusting text defaults', parameters: Adjust, success: Adjust.Result, failure: RequestFailure }),
    Tool.make('preflight', {
        description: 'Reads preflight rows per document, absent document reading every document with live preflight, absent profile reading the finished live results under the panel profile, each read waiting for the preflight process every live check restarts',
        parameters: Preflight,
        success: Preflight.Result,
        failure: RequestFailure,
    }).annotate(Tool.Readonly, true),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tools };
