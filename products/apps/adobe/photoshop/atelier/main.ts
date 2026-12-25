import { InterfaceSource } from '@rasm/macos-automation/interface/source';
import { Photoshop } from '@rasm/photoshop/application';
import { toolbar } from '@rasm/photoshop/toolbar';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve(Photoshop, { interface: InterfaceSource.toolbar(toolbar) }).pipe(Effect.runFork);
