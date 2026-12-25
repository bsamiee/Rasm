import { InDesign } from '@rasm/indesign/application';
import { InDesignTools } from '@rasm/indesign/tools';
import { workspace } from '@rasm/indesign/workspace';
import { PeerTools } from '@rasm/mcp/protocol/peer-tools';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect, Layer } from 'effect';
import { typesetting } from '#/typesetting';

// --- [COMPOSITION] ---------------------------------------------------------------------

const tools = PeerTools.toLayer(InDesignTools, { descriptions: { call: 'atelier://object-model/indesign/{name} lists its parameters' } }).pipe(Layer.provide(InDesignTools.layer));

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve(InDesign, { interface: workspace, tools: [PeerTools.Rpcs, tools], panels: { typesetting } }).pipe(Effect.runFork);
