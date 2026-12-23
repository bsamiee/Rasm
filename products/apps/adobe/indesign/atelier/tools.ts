import { inspect } from '@rasm/indesign/inspection/inspect';
import { preflight } from '@rasm/indesign/preflight';
import { Handlers } from '@rasm/indesign/requests/handlers';
import { AdjustRequest, CallRequest, ChangeRequest, FindChangeRequest, InspectRequest, PreflightRequest } from '@rasm/indesign/requests/payloads';
import { InDesign } from '@rasm/indesign/scripting/application';
import { PeerTools } from '@rasm/mcp/protocol/peer-tools';
import { UxpPeer } from '@rasm/uxp/peer';
import { Effect, flow, Layer } from 'effect';
import { Tool, Toolkit } from 'effect/ai';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Tools = Toolkit.make(
    Tool.make('read', {
        description: 'Reads an object view with named fields, or collection members with named fields. With no fields, a viewed object reads its collections, another object every field, and a member none. slice cuts members and style runs of text',
        parameters: InspectRequest,
        success: InspectRequest.Result,
        failure: UxpPeer.Failure,
    }).annotate(Tool.Readonly, true),
    Tool.make('change', { description: 'Writes object fields in one undo step. One refused field rolls back the step, and the failure names each refused field by path', parameters: ChangeRequest, success: ChangeRequest.Result, failure: UxpPeer.Failure }),
    Tool.make('call', { description: 'Calls an object or collection method (add, remove, place, exportFile) in one undo step. atelier://object-model/indesign/{name} lists its parameters', parameters: CallRequest, success: CallRequest.Result, failure: UxpPeer.Failure }),
    Tool.make('find_change', {
        description: 'Finds matches and, when change is given, changes each in one undo step, with preferences reset before and restored after. scope takes a document, story, text, or page item, the current document when absent. slice cuts listed matches',
        parameters: FindChangeRequest,
        success: FindChangeRequest.Result,
        failure: UxpPeer.Failure,
    }),
    Tool.make('adjust', { description: 'Adds kerning, tracking, baseline shift, or mark offsets in one undo step. Text defaults refuse kerning', parameters: AdjustRequest, success: AdjustRequest.Result, failure: UxpPeer.Failure }),
    Tool.make('preflight', {
        description: 'Reads preflight issues per document, every open one with live preflight on when document is absent. With no profile, finished live results return at once, else a run under the live or working profile waits for its end',
        parameters: PreflightRequest,
        success: PreflightRequest.Result,
        failure: UxpPeer.Failure,
    }).annotate(Tool.Readonly, true),
);

const InDesignTools = PeerTools.toLayer(Tools).pipe(
    Layer.provide(
        Tools.toLayer(
            InDesign.useSync((indesign) => {
                const provide = Effect.provideService(InDesign, indesign);
                return { read: flow(inspect, provide), change: flow(Handlers.change, provide), call: flow(Handlers.call, provide), find_change: flow(Handlers.findChange, provide), adjust: flow(Handlers.adjust, provide), preflight: flow(preflight, provide) };
            }),
        ),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignTools };
