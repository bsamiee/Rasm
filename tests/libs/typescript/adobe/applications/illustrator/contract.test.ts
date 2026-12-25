import { Illustrator } from '@rasm/illustrator/application';
import { illustrator } from '@rasm/testing-adobe/contracts/illustrator';
import { Layer } from 'effect';
import { FakeIllustrator } from '#/fake-illustrator';

// --- [TESTS] ---------------------------------------------------------------------------

illustrator.onDouble(Layer.effect(Illustrator, Illustrator.make).pipe(Layer.provideMerge(Layer.effect(FakeIllustrator, FakeIllustrator.make))), { execute: Illustrator.execute, state: FakeIllustrator.useSync(({ documents: [, document] }) => ({ document: document.fullName, item: 'item-b' })) });
