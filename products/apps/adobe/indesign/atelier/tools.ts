import { inspect } from '@rasm/indesign/inspection/inspect';
import { PreflightProcess } from '@rasm/indesign/preflight';
import { Handlers } from '@rasm/indesign/requests/handlers';
import { Requests } from '@rasm/indesign/requests/payloads';
import { InDesign } from '@rasm/indesign/scripting/application';
import { PeerTools } from '@rasm/mcp/protocol/peer-tools';
import { Effect, flow, Layer } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const InDesignTools = PeerTools.toLayer(Requests, { descriptions: { call: 'atelier://object-model/indesign/{name} lists its parameters' } }).pipe(
    Layer.provide(
        Requests.toLayer(
            InDesign.useSync((indesign) => {
                const provide = Effect.provideService(InDesign, indesign);
                return { read: flow(inspect, provide), change: flow(Handlers.change, provide), call: flow(Handlers.call, provide), find_change: flow(Handlers.findChange, provide), adjust: flow(Handlers.adjust, provide), preflight: flow(PreflightProcess.run, provide) };
            }),
        ),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignTools };
