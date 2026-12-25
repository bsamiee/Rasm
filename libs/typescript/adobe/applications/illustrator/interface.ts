import { InterfaceSource } from '@rasm/macos-automation/interface/source';
import { Illustrator } from '#/application';

// --- [OPERATIONS] ----------------------------------------------------------------------

const IllustratorInterface = InterfaceSource.toolbar({ current: Illustrator.activeTool, select: Illustrator.selectTool });

// --- [EXPORTS] -------------------------------------------------------------------------

export { IllustratorInterface };
