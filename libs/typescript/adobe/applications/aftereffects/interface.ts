import { InterfaceSource } from '@rasm/macos-automation/interface/source';
import { AfterEffects } from '#/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const AfterEffectsInterface = InterfaceSource.toolbar({ activeTool: AfterEffects.activeTool, tools: AfterEffects.tools, selectTool: AfterEffects.selectTool });

// --- [EXPORTS] -------------------------------------------------------------------------

export { AfterEffectsInterface };
