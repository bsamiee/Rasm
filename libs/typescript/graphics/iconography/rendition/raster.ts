import { Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Channel = Schema.Literals(['r', 'g', 'b', 'a']);
const Pixels = Schema.Int.check(Schema.isGreaterThan(0));

class Raster extends Schema.Class<Raster, { readonly brand: unique symbol }>('Raster')(
    Schema.Struct({
        width: Pixels,
        height: Pixels,
        order: Schema.TemplateLiteralParser([Channel, Channel, Channel, Channel]).check(Schema.makeFilter((order) => new Set(order).size === Channel.literals.length || `channel order ${order.join('')} repeats a channel`)),
        data: Schema.Uint8Array,
    }).check(Schema.makeFilter(({ width, height, order, data }) => data.byteLength === width * height * order.length || `${data.byteLength} bytes hold no ${width}x${height} ${order.join('')} raster`)),
) {
    // --- [CONSTRUCTORS]

    static readonly fromImageData = ({ width, height, data }: { readonly width: number; readonly height: number; readonly data: Uint8Array }): Raster => Raster.make({ width, height, order: Channel.literals, data });

    // --- [OPERATIONS]

    reorder(order: Raster['order']): Raster {
        const source = order.map((channel) => this.order.indexOf(channel));
        return Raster.make({ width: this.width, height: this.height, order, data: this.data.map((_, index) => this.data[index - (index % order.length) + (source[index % order.length] ?? 0)] ?? 0) });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Raster };
