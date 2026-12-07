import type { RasterProps } from 'claude-code';
import { type Array, Context, Data, type Effect } from 'effect';
import type { makeUi } from '#/host/ui';

// --- [TYPES] ---------------------------------------------------------------------------

type Asked = Effect.Success<ReturnType<makeUi['Service']['ask']>>;
type Answer<L> = {
    readonly [K in Asked['_tag']]: K extends 'Picked' ? Omit<Extract<Asked, { readonly _tag: K }>, 'labels'> & { readonly labels: Array.NonEmptyReadonlyArray<L> } : Extract<Asked, { readonly _tag: K }>;
}[Asked['_tag']];
interface Answers extends Data.TaggedEnum.WithGenerics<1> {
    readonly taggedEnum: Answer<this['A']>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const UNSET = 0x01_00_00_00;

// --- [SERVICES] ------------------------------------------------------------------------

class Ui extends Context.Service<Ui, makeUi['Service']>()('@rasm/claude-harness/ui') {
    static readonly Answer = Data.taggedEnum<Answers>();
    static readonly paint = (props: Omit<RasterProps, 'cells'>, cell: (column: number, row: number) => { readonly glyph: string; readonly foreground?: number | undefined; readonly background?: number | undefined }): RasterProps => {
        const [columns, rows] = [Math.max(0, Math.trunc(props.columns)), Math.max(0, Math.trunc(props.rows))];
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
