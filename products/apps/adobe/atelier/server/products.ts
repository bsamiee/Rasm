import { AcrobatProduct } from '@rasm/acrobat/product.node';
import { AfterEffectsProduct } from '@rasm/aftereffects/product.node';
import { IllustratorProduct } from '@rasm/illustrator/product.node';
import { InDesignProduct } from '@rasm/indesign/product.node';
import { MediaEncoderProduct } from '@rasm/mediaencoder/product.node';
import { PhotoshopProduct } from '@rasm/photoshop/product.node';
import { PremiereProProduct } from '@rasm/premierepro/product.node';
import { Record } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const products = Record.fromIterableWith(
    Record.toEntries({ photoshop: PhotoshopProduct, premierepro: PremiereProProduct, indesign: InDesignProduct, illustrator: IllustratorProduct, aftereffects: AfterEffectsProduct, mediaencoder: MediaEncoderProduct, acrobat: AcrobatProduct }),
    ([host, product]) => [product.code, { host, ...product }] as const,
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { products };
