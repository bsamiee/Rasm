import { Record } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface SvgShape {
    readonly name: string;
    readonly attributes: Record.ReadonlyRecord<string, string | number>;
    readonly children?: readonly SvgShape[];
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const print = ({ name, attributes, children = [] }: SvgShape): string => `<${name}${Record.collect(attributes, (key, value) => ` ${key}='${`${value}`.replaceAll(/[&'<]/gv, (character) => `&#${character.charCodeAt(0)};`)}'`).join('')}>${children.map(print).join('')}</${name}>`;

const svgImage = (attributes: SvgShape['attributes'], children: readonly SvgShape[]): string => `url("data:image/svg+xml,${encodeURIComponent(print({ name: 'svg', attributes: { xmlns: 'http://www.w3.org/2000/svg', width: '100%', height: '100%', ...attributes }, children }))}")`;

// --- [EXPORTS] -------------------------------------------------------------------------

export { svgImage, type SvgShape };
