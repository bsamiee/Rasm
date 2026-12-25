import { acrobatContract } from '@rasm/testing-adobe/contracts/acrobat';
import { afterEffectsContract } from '@rasm/testing-adobe/contracts/after-effects';
import { illustratorContract } from '@rasm/testing-adobe/contracts/illustrator';
import { inDesignContract } from '@rasm/testing-adobe/contracts/indesign';
import { mediaEncoderContract } from '@rasm/testing-adobe/contracts/media-encoder';
import { photoshopContract } from '@rasm/testing-adobe/contracts/photoshop';
import { premiereProContract } from '@rasm/testing-adobe/contracts/premiere-pro';

// --- [TESTS] ---------------------------------------------------------------------------

[acrobatContract, afterEffectsContract, illustratorContract, inDesignContract, mediaEncoderContract, photoshopContract, premiereProContract].forEach((contract) => {
    contract.inApplication();
});
