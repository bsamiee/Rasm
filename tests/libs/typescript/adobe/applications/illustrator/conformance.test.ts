import { Illustrator } from '@rasm/illustrator/application';
import { Layer } from 'effect';
import { conformance } from '#/conformance';
import { FakeIllustrator } from '#/fake-illustrator';

// --- [TESTS] ---------------------------------------------------------------------------

conformance.onDouble(Layer.effect(Illustrator, Illustrator.make).pipe(Layer.provideMerge(Layer.effect(FakeIllustrator, FakeIllustrator.make))), { execute: Illustrator.execute, state: FakeIllustrator.useSync(({ documents: [, document] }) => ({ document: document.fullName, item: 'item-b' })) });
