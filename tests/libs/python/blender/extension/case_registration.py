"""A refused registration releases acquired RNA and preserves RNA held by another owner."""

from pathlib import Path
from types import ModuleType
from typing import Annotated, override, TYPE_CHECKING

import bpy
from expression import Error, Ok

from rasm_extension.data import Identity, Refusal, Registration
from rasm_extension.settings import Attachment

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ----------------------------------------------------------------------------


class ProbeSettings(bpy.types.PropertyGroup):
    """Scene state that must follow the extension's registration scope."""

    samples: Annotated[int, bpy.props.IntProperty(name="Samples", default=13)]


class ForeignOperator(bpy.types.Operator):
    """Native operator held independently of the test registration."""

    bl_idname = "rasmtest.foreign"
    bl_label = "Foreign operator"

    @override
    def execute(self, context: bpy.types.Context) -> "set[rna_enums.OperatorReturnItems]":
        """Leaves native proof that this operator is still callable."""
        assert context.scene is not None
        context.scene["foreign_ran"] = True
        return {"FINISHED"}


class RefusingOperator(ForeignOperator):
    """Registration callback that fails after Blender acquires the class."""

    bl_idname = "rasmtest.refusal"
    bl_label = "Refusing operator"

    @classmethod
    def register(cls) -> None:
        """Declines a late registration."""
        raise RuntimeError("refused by registration hook")


# --- [OPERATIONS] ------------------------------------------------------------------------


def run(addon: ModuleType, _artifacts: Path) -> None:
    """Exercise late native refusal, reenable, and a foreign class collision."""
    attachment = Attachment(key="probe_settings", form=ProbeSettings, owner=bpy.types.Scene)
    read = Identity.read(addon.__name__)
    assert isinstance(read, Ok), read
    pointer = read.ok.identifier(attachment.key)
    category, foreign = ForeignOperator.bl_idname.split(".")
    operators = getattr(bpy.ops, category)
    refusal = RefusingOperator.bl_idname.split(".")[1]
    scene = bpy.context.scene
    assert scene is not None
    assert pointer not in bpy.types.Scene.bl_rna.properties

    with Registration(addon.__name__, (attachment, RefusingOperator)).opened() as refused:
        assert isinstance(refused, Error), refused
        assert len(refused.error) == 1
        fault = refused.error[0]
        assert fault.reason == Refusal.UNREGISTERED
        assert fault.subject == RefusingOperator.__name__
        assert isinstance(fault.cause, RuntimeError)
        assert str(fault.cause) == "refused by registration hook"

    assert pointer not in bpy.types.Scene.bl_rna.properties
    assert refusal not in dir(operators)
    assert "bl_rna" not in vars(ProbeSettings)

    with Registration(addon.__name__, (attachment,)).opened() as enabled:
        assert isinstance(enabled, Ok), enabled
        settings = attachment.read(enabled.ok, scene)
        assert isinstance(settings, Ok), settings
        assert settings.ok.samples == 13
    assert pointer not in bpy.types.Scene.bl_rna.properties

    bpy.utils.register_class(ForeignOperator)
    try:
        assert getattr(operators, foreign)() == {"FINISHED"}
        del scene["foreign_ran"]
        with Registration(addon.__name__, (attachment, ForeignOperator)).opened() as refused:
            assert isinstance(refused, Error), refused
            assert len(refused.error) == 1
            fault = refused.error[0]
            assert fault.reason == Refusal.UNREGISTERED
            assert fault.subject == ForeignOperator.__name__
        assert foreign in dir(operators)
        assert getattr(operators, foreign)() == {"FINISHED"}
        assert scene["foreign_ran"] is True
        assert pointer not in bpy.types.Scene.bl_rna.properties
    finally:
        if ForeignOperator.is_registered:
            bpy.utils.unregister_class(ForeignOperator)
