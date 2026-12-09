import type { Raster } from '@rasm/color/image/raster';
import type { Box } from '@rasm/vector/primitives/box';
import { type Array, Context, type Effect, type Option } from 'effect';
import type { Icns } from '#/containers/icns';
import type { IconographyError } from '#/errors';
import type { Icon } from '#/icon';
import type { Frame } from '#/rendition/frame';
import type { Ink } from '#/rendition/ink';
import type { Theme } from '#/rendition/theme';

// --- [TYPES] ---------------------------------------------------------------------------

type Options = { readonly theme?: Theme; readonly frame?: Frame; readonly dpi?: number };

// --- [SERVICES] ------------------------------------------------------------------------

class Renderer extends Context.Service<
    Renderer,
    {
        readonly measure: (icon: Icon, options?: { readonly theme?: Theme }) => Effect.Effect<Option.Option<Box>, IconographyError>;
        readonly svg: (icon: Icon, options?: Omit<Options, 'theme' | 'dpi'> & { readonly theme?: Theme | typeof Theme.Schemes.Type; readonly optimize?: boolean }) => Effect.Effect<string, IconographyError>;
        readonly png: (icon: Icon, options?: Options) => Effect.Effect<Uint8Array, IconographyError>;
        readonly pixels: (icon: Icon, options?: Options & { readonly order?: typeof Raster.Channels.cases.Straight.Encoded.order }) => Effect.Effect<Raster, IconographyError>;
        readonly ico: (icon: Icon, options: Omit<Options, 'frame'> & { readonly sizes: Array.NonEmptyReadonlyArray<number>; readonly frame?: (size: number) => Frame }) => Effect.Effect<Uint8Array, IconographyError>;
        readonly icns: (icon: Icon, options?: Omit<Options, 'frame'> & { readonly types?: Array.NonEmptyReadonlyArray<keyof typeof Icns.types>; readonly frame?: (size: number) => Frame }) => Effect.Effect<Uint8Array, IconographyError>;
        readonly ink: (icon: Icon, options?: { readonly targetWidth?: number }) => Effect.Effect<Ink, IconographyError>;
    }
>()('@rasm/iconography/rendition/renderer') {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Renderer };
