import type { ElementChildren, ElementName, Elements, RasterProps, RenderChildren, RenderSurface } from 'claude-code';
import { type Effect, Predicate } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Props<N extends ElementName> = Parameters<{ [S in RenderSurface]: N extends keyof Elements[S] ? Elements[S][N] : never }[RenderSurface]>[0];
type Handler<T, R> = [T] extends [never] ? never : T extends (...args: infer A) => unknown ? (...args: A) => Effect.Effect<unknown, Error | { readonly _tag: string }, R> : T;
type Child<R> = Element<R> | Exclude<RenderChildren, readonly RenderChildren[]>;
type Element<R = never> = {
    readonly [N in ElementName]: { readonly _tag: N } & {
        readonly [K in keyof Props<N>]: K extends keyof ElementChildren ? Child<R> | readonly Child<R>[] : Handler<NonNullable<Props<N>[K]>, R>;
    };
}[ElementName];

// --- [CONSTANTS] -----------------------------------------------------------------------

const BLANK = 0x20;
const UNSET = 0x01_00_00_00;
const CELL_BYTES = 12;

// --- [MODELS] --------------------------------------------------------------------------

const Element = {
    is: <T extends Child<unknown>>(value: T): value is Extract<T, Element<unknown>> => Predicate.hasProperty(value, '_tag') && Object.hasOwn(value, '_tag') && Predicate.isString(value._tag) && !Object.hasOwn(value, 'type'),
    paint: (props: Omit<RasterProps, 'cells'>, cell: (column: number, row: number) => { readonly glyph: string; readonly foreground?: number | undefined; readonly background?: number | undefined }): RasterProps => {
        const columns = Math.max(0, Math.trunc(props.columns));
        const rows = Math.max(0, Math.trunc(props.rows));
        const total = columns * rows;
        const bytes = new Uint8Array(total * CELL_BYTES);
        const view = new DataView(bytes.buffer);
        for (let index = 0; index < total; index += 1) {
            const { glyph, foreground = UNSET, background = UNSET } = cell(index % columns, Math.trunc(index / columns));
            const offset = index * CELL_BYTES;
            view.setUint32(offset, glyph.codePointAt(0) ?? BLANK, true);
            view.setUint32(offset + 4, foreground, true);
            view.setUint32(offset + 8, background, true);
        }
        return { ...props, columns, rows, cells: bytes.toBase64() };
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Element };
