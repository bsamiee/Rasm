import { InterfaceSource } from '@rasm/macos-automation/interface/source';
import { AfterEffects } from '#/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const AfterEffectsInterface = InterfaceSource.toolbar({ current: AfterEffects.activeTool, listed: AfterEffects.tools, select: AfterEffects.selectTool });

// --- [EXPORTS] -------------------------------------------------------------------------

export { AfterEffectsInterface };
