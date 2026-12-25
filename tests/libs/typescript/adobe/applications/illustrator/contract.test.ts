import { Illustrator } from '@rasm/illustrator/application';
import { illustrator } from '@rasm/testing-adobe/contracts/illustrator';
import { FakeIllustrator } from '#/fake-illustrator';

// --- [TESTS] ---------------------------------------------------------------------------

illustrator.onFake(FakeIllustrator.layer, { execute: Illustrator.execute, state: FakeIllustrator.useSync(({ documents: [, document] }) => ({ document: document.fullName, item: 'item-b' })) });
