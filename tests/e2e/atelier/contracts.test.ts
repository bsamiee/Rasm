import { acrobat } from '@rasm/testing-adobe/contracts/acrobat';
import { afterEffects } from '@rasm/testing-adobe/contracts/after-effects';
import { illustrator } from '@rasm/testing-adobe/contracts/illustrator';
import { inDesign } from '@rasm/testing-adobe/contracts/indesign';
import { mediaEncoder } from '@rasm/testing-adobe/contracts/media-encoder';
import { photoshop } from '@rasm/testing-adobe/contracts/photoshop';
import { premierePro } from '@rasm/testing-adobe/contracts/premiere-pro';

// --- [TESTS] ---------------------------------------------------------------------------

[acrobat, afterEffects, illustrator, inDesign, mediaEncoder, photoshop, premierePro].forEach((contract) => {
    contract.inApplication();
});
