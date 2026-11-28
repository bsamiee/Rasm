import type { RasterProps } from 'claude-code';
import { Array, Context } from 'effect';
import type { makeDraft, makePanes, makePlaced, makeTheme } from '#/host/ui';

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNSET = 0x01_00_00_00;

// --- [SERVICES] ------------------------------------------------------------------------

class Draft extends Context.Service<Draft, ReturnType<typeof makeDraft>>()('@rasm/claude-code/ui/screen/Draft') {}
class Panes extends Context.Service<Panes, ReturnType<typeof makePanes>>()('@rasm/claude-code/ui/screen/Panes') {}
class Placed extends Context.Service<Placed, ReturnType<typeof makePlaced>>()('@rasm/claude-code/ui/screen/Placed') {
    static readonly paint = (props: Omit<RasterProps, 'cells'>, cell: (column: number, row: number) => { readonly glyph: string; readonly foreground?: number; readonly background?: number }): RasterProps => ({
        ...props,
        cells: new Uint8Array(Uint32Array.from(Array.makeBy(props.columns * props.rows, (index) => cell(index % props.columns, Math.trunc(index / props.columns))).flatMap(({ glyph, foreground = UNSET, background = UNSET }) => [glyph.codePointAt(0) ?? 0, foreground, background])).buffer).toBase64(),
    });
}
class Theme extends Context.Service<Theme, ReturnType<typeof makeTheme>>()('@rasm/claude-code/ui/screen/Theme') {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Draft, Panes, Placed, Theme };
