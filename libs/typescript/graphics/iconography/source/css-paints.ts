import { Data, Function, Match, type Option } from 'effect';
import { _collections } from 'svgo/browser';
import { type CssNode, findAll, generate, lexer, type ParseOptions, parse } from '#css-tree';

// --- [TYPES] ---------------------------------------------------------------------------

type Declaration = { readonly property: string; readonly value: CssNode; readonly colors: readonly CssNode[]; readonly fixed: readonly CssNode[] };

class CssPaints extends Data.Class<{ readonly css: CssNode; readonly declarations: readonly Declaration[] }> {
    static readonly ofStyles = (text: string, context: ParseOptions['context']): CssPaints => {
        const css = parse(text, { context });
        return new CssPaints({ css, declarations: findAll(css, Function.constTrue).flatMap((node) => (node.type === 'Declaration' ? [declaration(node.property.toLowerCase(), node.value)] : [])) });
    };

    static readonly ofAttribute = (name: string, text: string): Option.Option<CssPaints> =>
        Match.value(name).pipe(
            Match.when('style', () => CssPaints.ofStyles(text, 'declarationList')),
            Match.when(
                (property) => _collections.colorsProps.has(property),
                (property) => {
                    const css = parse(text, { context: 'value' });
                    return new CssPaints({ css, declarations: [declaration(property, css)] });
                },
            ),
            Match.option,
        );

    toCurrentColor(isPainted: (property: string) => boolean): string {
        const fixed = new Set(this.declarations.flatMap((entry) => (isPainted(entry.property) ? entry.fixed : [])));
        return generate(this.css, { decorator: (handlers) => ({ ...handlers, node: (node) => handlers.node(fixed.has(node) ? { type: 'Identifier', name: 'currentColor' } : node) }) });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const declaration = (property: string, value: CssNode): Declaration => {
    const isNamed = (node: CssNode, color: string) => node.type === 'Identifier' && node.name.toLowerCase() === color;
    const nodes = value.type === 'Value' ? lexer.findValueFragments(property, value, 'Type', 'color').flatMap((fragment) => fragment.nodes.toArray()) : [];
    const colors = nodes.filter((node) => !isNamed(node, 'transparent'));
    return { property, value, colors, fixed: colors.filter((node) => !isNamed(node, 'currentcolor')) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { CssPaints };
