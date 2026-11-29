import type { ScriptJustification } from '#/composition/justification';
import { kashidaJustification } from '#/scripts/arabic/kashida';
import { offsetMarks } from '#/scripts/arabic/marks';
import type { ShapedText } from '#/shaping/shaped-text';
import type { TextStyle } from '#/style';

// --- [COMPOSITION] ---------------------------------------------------------------------

const scriptJustifications: readonly ScriptJustification[] = [kashidaJustification];
const scriptPositioning: readonly ((glyphs: ShapedText['glyphs'], style: TextStyle) => ShapedText['glyphs'])[] = [offsetMarks];

// --- [EXPORTS] -------------------------------------------------------------------------

export { scriptJustifications, scriptPositioning };
