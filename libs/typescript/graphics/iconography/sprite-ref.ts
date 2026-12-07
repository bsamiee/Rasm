import type { Box } from '@rasm/vector/box';
import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const XmlId = Schema.String.check(Schema.isPattern(/^[A-Za-z_][A-Za-z0-9._-]*$/u));
const SymbolName = Schema.String.check(Schema.isPattern(/^[A-Za-z0-9._-]+$/u));
const Prefix = Schema.Union([Schema.Literal(''), XmlId]);

class SpriteRef extends Schema.Opaque<SpriteRef>()(
    Schema.Struct({
        id: XmlId,
        href: Schema.TemplateLiteral(['#', XmlId]),
        viewBox: Schema.NonEmptyString,
    }).check(Schema.makeFilter(({ id, href }) => href === `#${id}` || `href '${href}' must match '#${id}'`)),
) {
    // --- [SCHEMAS]

    static readonly XmlId = XmlId;
    static readonly SymbolName = SymbolName;
    static readonly Prefix = Prefix;

    // --- [CONSTRUCTORS]

    static readonly of = (prefix: string, name: string, box: Box): SpriteRef => {
        const id = `${prefix}${name}`;
        return SpriteRef.make({ id, href: `#${id}`, viewBox: box.toViewBox() });
    };
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SpriteRef };
