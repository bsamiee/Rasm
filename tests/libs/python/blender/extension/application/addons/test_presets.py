"""Name resolution between stock and user presets."""

from contextlib import ExitStack

from bl_operators.presets import AddPresetBase
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.settings.presets import Preset
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


class Exposure(msgspec.Struct, frozen=True, kw_only=True):
    """Gain and offset stored together in an exposure preset."""

    gain: float
    offset: float


# --- [TESTS] ----------------------------------------------------------------------------


def test_user_preset_shadows_stock_and_rename_reveals_stock(addon: Addon) -> None:
    """A file saved under the name of a stock preset takes its place, and a rename gives the place back without modifying the user values."""
    stock = Exposure(gain=1.25, offset=-0.125)
    user = Exposure(gain=2.5, offset=0.75)
    stock_stem = str(AddPresetBase.as_filename("Teal & Orange"))
    renamed_stem = str(AddPresetBase.as_filename("Studio Warm"))
    preset = Preset(key="exposure", decoder=msgspec.json.Decoder(Exposure), stock={"Teal & Orange": stock})
    assert [label for _, label, *_ in preset.entries(preset.listed(addon))] == ["Teal & Orange"]
    assert settled(preset.loaded(addon, stock_stem)) == stock

    with ExitStack() as cleanup:
        saved = settled(preset.saved(addon, "Teal & Orange", user))
        cleanup.callback(saved.unlink, missing_ok=True)
        refused(preset.saved(addon, " Teal & Orange ", stock), Reason.UNWRITABLE)
        assert msgspec.json.decode(saved.read_bytes(), type=Exposure) == user
        assert list(preset.listed(addon)) == [stock_stem]
        assert settled(preset.loaded(addon, stock_stem)) == user

        renamed = settled(preset.renamed(saved, "Studio Warm"))
        cleanup.callback(renamed.unlink, missing_ok=True)
        assert settled(preset.loaded(addon, stock_stem)) == stock
        assert settled(preset.loaded(addon, renamed_stem)) == user
        assert not saved.exists()
