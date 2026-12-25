import type { Raster } from '@rasm/color/image/raster';
import type { Box } from '@rasm/vector/primitives/box';
import { Context, type Effect, Layer, type Option, Schema } from 'effect';
import type { IconographyError } from '#/errors';
import type { IconFamily } from '#/family';
import { Frame } from '#/rendering/frame';
import type { Ink } from '#/rendering/ink';
import { IconTheme } from '#/rendering/theme';
import type { Master } from '#/source/master';

// --- [TYPES] ---------------------------------------------------------------------------

const Rendition = Schema.Struct({ theme: Schema.optionalKey(IconTheme), frame: Schema.optionalKey(Frame), dpi: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))) });

class Renderer extends Context.Service<
    Renderer,
    {
        readonly png: (icon: IconFamily, rendition?: typeof Rendition.Type) => Effect.Effect<Uint8Array, IconographyError>;
        readonly bitmap: (icon: IconFamily, rendition?: typeof Rendition.Type) => Effect.Effect<Raster, IconographyError>;
        readonly svg: (icon: IconFamily, rendition?: typeof Rendition.Type & { readonly dark?: IconTheme }) => Effect.Effect<Master, IconographyError>;
        readonly ink: (icon: IconFamily, targetWidth?: number) => Effect.Effect<Ink, IconographyError>;
        readonly measure: (icon: IconFamily, theme?: IconTheme) => Effect.Effect<Option.Option<Box>, IconographyError>;
    }
>()('@rasm/iconography/rendering/renderer') {
    static readonly Rendition = Rendition;
    static readonly driver = <Options, E, R>(make: (options?: Options) => Effect.Effect<Renderer['Service'], E, R>) => ({ layer: (options?: Options) => Layer.effect(Renderer, make(options)) });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Renderer };
