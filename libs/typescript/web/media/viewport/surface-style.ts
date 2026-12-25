import { Data, Equal, Predicate, Record, Schema } from 'effect';
import type { Node, TSL, Vector4 } from 'three/webgpu';

// --- [TYPES] ---------------------------------------------------------------------------

class SurfaceStyle extends Data.Class<{ draw(color: Node<'vec4'>, form: { readonly tsl: typeof TSL; readonly uniforms: Readonly<Record<string, Node>>; readonly options: object }): Node<'vec4'>; readonly uniforms: Readonly<Record<string, number | string>>; readonly options: object }> {
    static readonly define = <const Uniforms extends Readonly<Record<string, Schema.Codec<number | string>>>, const Options extends Schema.Struct.Fields>(
        fields: { readonly uniforms: Uniforms; readonly options: Options },
        draw: (color: Node<'vec4'>, form: { readonly tsl: typeof TSL; readonly uniforms: { readonly [Name in keyof Uniforms]: Uniforms[Name]['Type'] extends number ? Node<'float'> : Node<'vec4'> }; readonly options: Schema.Struct.Type<Options> }) => Node<'vec4'>,
    ) => {
        const uniforms = Schema.Struct(fields.uniforms);
        const options = Schema.Struct(fields.options);
        return (values: (typeof uniforms)['~type.make.in'] & (typeof options)['~type.make.in']): SurfaceStyle => new SurfaceStyle({ draw, uniforms: uniforms.make(values), options: options.make(values) });
    };

    drawsLike({ draw, options }: SurfaceStyle): boolean {
        return this.draw === draw && Equal.equals(this.options, options);
    }

    over(color: Node<'vec4'>, tsl: typeof TSL, read: (name: string) => number | Vector4 | undefined): Node<'vec4'> {
        const uniforms = Record.map(this.uniforms, (quantity, name) => {
            const uniform: Node = (Predicate.isNumber(quantity) ? tsl.uniform('float') : tsl.uniform('vec4')).setGroup(tsl.renderGroup);
            return uniform.onRenderUpdate(() => read(name));
        });
        return this.draw(color, { tsl, uniforms, options: this.options });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { SurfaceStyle };
