import { Record } from 'effect';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

interface SvgNode {
    readonly name: string;
    readonly attributes: Record.ReadonlyRecord<string, string | number>;
    readonly children?: readonly SvgNode[];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const print = ({ name, attributes, children = [] }: SvgNode): string => `<${name}${Record.collect(attributes, (key, value) => ` ${key}='${`${value}`.replaceAll(/[&'<]/gv, (character) => `&#${character.charCodeAt(0)};`)}'`).join('')}>${children.map(print).join('')}</${name}>`;

const SvgNode = {
    element: <Msg>(h: Pick<Html.H<Msg>, 'el'>, { name, attributes, children = [] }: SvgNode): View.BuilderRef<Msg> =>
        h
            .el(name)
            .attrs(Record.map(attributes, (value) => `${value}`))
            .children(...children.map((child) => SvgNode.element(h, child))),
    image: (size: SvgNode['attributes'], ...children: readonly SvgNode[]): string => `url("data:image/svg+xml,${encodeURIComponent(print({ name: 'svg', attributes: { xmlns: 'http://www.w3.org/2000/svg', width: '100%', height: '100%', ...size }, children }))}")`,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SvgNode };
