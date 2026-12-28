"""What an add-on registers from this package."""

from functools import cached_property

import msgspec

from rasm.addons.addon import Addon
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished
from rasm.addons.registration.declarations import Declarations
from rasm.image_data.color.configuration import UserConfig
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class ConfigCommands(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Commands that install a color configuration for the user and take it back."""

    config: UserConfig

    @cached_property
    def installing(self) -> Operator:
        """Command installing the configuration."""
        return Operator(run=self.install_config, options=frozenset())

    @cached_property
    def removing(self) -> Operator:
        """Command restoring the configuration the first installation replaced."""
        return Operator(run=self.remove_config, options=frozenset())

    def install_config(self, call: Call) -> Outcome[Finished]:
        """Install extension view transforms read on restart."""
        return self.config.install(call.addon.manifest.id).map(lambda path: Finished(reports=(("INFO", f"Installed {path}, restart Blender to read it"),)))

    def remove_config(self, call: Call) -> Outcome[Finished]:
        """Restore the color configuration the first installation replaced, read on restart."""
        return self.config.restore(call.addon.manifest.id).map(lambda path: Finished(reports=(("INFO", f"Restored {path}, restart Blender to read it"),)))

    def declarations(self, _addon: Addon) -> Declarations:
        """Returns both commands."""
        return (self.installing, self.removing)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ConfigCommands"]
