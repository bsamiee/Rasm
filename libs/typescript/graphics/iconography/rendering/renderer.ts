import type { Bitmap } from '@rasm/color/image/bitmap';
import type { Box } from '@rasm/vector/primitives/box';
import { type Config, Context, Effect, Layer, type Option, Schema } from 'effect';
import type { IconographyError } from '#/errors';
import type { IconFamily } from '#/family';
import { Frame } from '#/rendering/frame';
import type { Ink } from '#/rendering/ink';
import { IconTheme } from '#/rendering/theme';
import type { Master } from '#/source/master';

// --- [TYPES] ---------------------------------------------------------------------------

const Rendition = Schema.Struct({ theme: Schema.optionalKey(IconTheme), mode: Schema.optionalKey(IconTheme.Mode), frame: Schema.optionalKey(Frame), opacity: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))), dpi: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))) });

class Renderer extends Context.Service<
    Renderer,
    {
        readonly png: (icon: IconFamily, rendition?: typeof Rendition.Type) => Effect.Effect<Uint8Array, IconographyError>;
        readonly bitmap: (icon: IconFamily, rendition?: typeof Rendition.Type) => Effect.Effect<Bitmap, IconographyError>;
        readonly svg: (icon: IconFamily, rendition?: typeof Rendition.Type) => Effect.Effect<Master, IconographyError>;
        readonly ink: (icon: IconFamily, targetWidth?: number) => Effect.Effect<Ink, IconographyError>;
        readonly measure: (icon: IconFamily, rendition?: Pick<typeof Rendition.Type, 'theme' | 'mode'>) => Effect.Effect<Option.Option<Box>, IconographyError>;
    }
>()('@rasm/iconography/rendering/renderer') {
    static readonly Rendition = Rendition;

    static readonly driver = <Options extends readonly [options?: unknown], E, R>(make: ((...options: Options) => Effect.Effect<Renderer['Service'], E, R>) & ((options: Options[0]) => Effect.Effect<Renderer['Service'], E, R>)) => ({
        layer: (...options: Options) => Layer.effect(Renderer, make(...options)),
        layerConfig: (options: Config.Config<Options[0]>) =>
            Layer.effect(
                Renderer,
                Effect.flatMap(options, (settings: Options[0]) => make(settings)),
            ),
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Renderer };
