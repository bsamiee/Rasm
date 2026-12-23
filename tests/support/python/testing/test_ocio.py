"""Session ownership of OpenColorIO configuration."""

import pytest

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("hosted", [False, True], ids=["standalone", "blender"])
def test_ocio_config_selects_host_and_is_session_scoped(pytester: pytest.Pytester, *, hosted: bool) -> None:
    """Each session captures its selected config once and owns its mutations."""
    pytester.makepyfile(
        PyOpenColorIO="""
        from dataclasses import dataclass

        loads = []

        @dataclass
        class Config:
            name: str

            @staticmethod
            def CreateFromBuiltinConfig(name):
                loaded = Config(name)
                loads.append(loaded)
                return loaded

        live_config = Config("Blender active config")

        def GetCurrentConfig():
            loads.append(live_config)
            return live_config
    """
    )
    expected = "Blender active config" if hosted else "ocio://default"
    pytester.makepyfile(
        test_ocio=f"""
        import sys
        from types import ModuleType
        import PyOpenColorIO

        sys.modules["bpy"] = ModuleType("bpy") if {hosted!r} else None

        def test_config_source(ocio_config):
            assert ocio_config.name == {expected!r}
            assert len(PyOpenColorIO.loads) == 1

        def test_config_edits_stay_local(ocio_config, monkeypatch):
            monkeypatch.setattr(ocio_config, "name", "session edit")
            assert PyOpenColorIO.live_config.name == "Blender active config"
            assert len(PyOpenColorIO.loads) == 1
    """
    )
    pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "rasm.testing.plugin", "-p", "rasm.testing.ocio").assert_outcomes(passed=2)
