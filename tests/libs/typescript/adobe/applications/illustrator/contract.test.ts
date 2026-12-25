import { Illustrator } from '@rasm/illustrator/application';
import { illustratorContract } from '@rasm/testing-adobe/contracts/illustrator';
import { FakeIllustrator } from '#/fake-illustrator';

// --- [TESTS] ---------------------------------------------------------------------------

illustratorContract.onFake(FakeIllustrator.layer, { execute: Illustrator.execute, state: FakeIllustrator.useSync(({ documents: [, document] }) => ({ document: document.fullName, item: 'item-b' })) });
