import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Photoshop } from '@rasm/photoshop/application';
import { toolbar } from '@rasm/photoshop/toolbar';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Effect } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

UxpPlugin.serve(Photoshop, { interface: InterfaceDescription.fromToolbar(toolbar) }).pipe(Effect.runFork);
