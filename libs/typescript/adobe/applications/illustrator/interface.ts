import { InterfaceSource } from '@rasm/macos-automation/interface/source';
import { Illustrator } from '#/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const IllustratorInterface = InterfaceSource.toolbar({ activeTool: Illustrator.activeTool, selectTool: Illustrator.selectTool });

// --- [EXPORTS] -------------------------------------------------------------------------

export { IllustratorInterface };
