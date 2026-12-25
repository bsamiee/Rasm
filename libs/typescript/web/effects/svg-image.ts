import { Record } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface SvgNode {
    readonly name: string;
    readonly attributes: Record.ReadonlyRecord<string, string | number>;
    readonly children?: readonly SvgNode[];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const print = ({ name, attributes, children = [] }: SvgNode): string => `<${name}${Record.collect(attributes, (key, value) => ` ${key}='${`${value}`.replaceAll(/[&'<]/gv, (character) => `&#${character.charCodeAt(0)};`)}'`).join('')}>${children.map(print).join('')}</${name}>`;

const svgImage = (attributes: SvgNode['attributes'], children: readonly SvgNode[]): string => `url("data:image/svg+xml,${encodeURIComponent(print({ name: 'svg', attributes: { xmlns: 'http://www.w3.org/2000/svg', width: '100%', height: '100%', ...attributes }, children }))}")`;

// --- [EXPORTS] -------------------------------------------------------------------------

export { svgImage, type SvgNode };
