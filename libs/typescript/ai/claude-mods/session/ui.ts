import type { RasterProps } from 'claude-code';
import { Context, type Effect } from 'effect';
import type { makeUi } from '#/host/ui';

// --- [VALUES] --------------------------------------------------------------------------

const UNSET = 0x01_00_00_00;

// --- [TYPES] ---------------------------------------------------------------------------

class Ui extends Context.Service<Ui, Effect.Success<ReturnType<typeof makeUi>>['service']>()('@rasm/claude-mods/session/ui') {
    static readonly paint = (props: Omit<RasterProps, 'cells'>, cell: (column: number, row: number) => { readonly glyph: string; readonly foreground?: number | undefined; readonly background?: number | undefined }): RasterProps => {
        const columns = Math.max(0, Math.trunc(props.columns));
        const rows = Math.max(0, Math.trunc(props.rows));
        const words = Uint32Array.from(
            globalThis.Array.from({ length: columns * rows }, (_, index) => {
                const { glyph, foreground = UNSET, background = UNSET } = cell(index % columns, Math.trunc(index / columns));
                return [glyph.codePointAt(0) ?? 0x20, foreground, background];
            }).flat(),
        );
        return { ...props, columns, rows, cells: new Uint8Array(words.buffer).toBase64() };
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ui };
