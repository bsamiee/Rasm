"""What an add-on registers from this package."""

from collections.abc import Callable
from functools import cached_property
from pathlib import Path

import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished
from rasm.addons.registration.declarations import Declarations
from rasm.image_data.color import UserConfig
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class ConfigCommands(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Commands that install a color configuration for the user and take it back."""

    config: UserConfig

    @cached_property
    def installing(self) -> Operator:
        """Command installing the configuration."""
        return self._command(self.config.install, "install_config", "Install extension view transforms read on restart", "Installed")

    @cached_property
    def removing(self) -> Operator:
        """Command restoring the configuration the first installation replaced."""
        return self._command(self.config.restore, "remove_config", "Restore the color configuration the first installation replaced, read on restart", "Restored")

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns both commands."""
        return (self.installing, self.removing)

    @staticmethod
    def _command(change: Callable[[str], Outcome[Path]], key: str, description: str, action: str) -> Operator:
        def run(call: Call) -> Outcome[Finished]:
            return change(call.addon.manifest.id).map(lambda path: Finished(reports=(("INFO", f"{action} {path}, restart Blender to read it"),)))

        return Operator(key=key, description=description, run=run, options=frozenset())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ConfigCommands"]
