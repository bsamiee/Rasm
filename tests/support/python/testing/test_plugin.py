"""Settings and fixtures a session has with the plugin, and the OpenColorIO configuration it hands out."""

from textwrap import dedent

import pytest

# --- [FIXTURES] -------------------------------------------------------------------------


def _install_binding(pytester: pytest.Pytester, /) -> None:
    """Install a stand-in for the binding of OpenColorIO, which Blender's interpreter alone has."""
    (pytester.mkdir("opencolorio-2.5.dist-info") / "METADATA").write_text("Metadata-Version: 2.4\nName: opencolorio\nVersion: 2.5\n", encoding="utf-8")
    pytester.makepyfile(
        PyOpenColorIO="""
        from dataclasses import dataclass

        read = []

        @dataclass
        class Config:
            name: str

            @staticmethod
            def CreateFromBuiltinConfig(name):
                read.append(name)
                return Config(name)

        active = Config("active in Blender")

        def GetCurrentConfig():
            read.append(active.name)
            return active
    """
    )


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("profile, examples, options", [("default", 40, ()), ("thorough", 250, ("-p", "no:cacheprovider"))], ids=["default", "thorough-without-cache"])
def test_hypothesis_takes_the_profile_and_keeps_its_files_in_the_cache_of_the_session(
    pytester: pytest.Pytester, monkeypatch: pytest.MonkeyPatch, profile: str, examples: int, options: tuple[str, ...]
) -> None:
    """No deadline fails a slow machine, and Hypothesis writes where it did before once pytest ends."""
    monkeypatch.setenv("HYPOTHESIS_STORAGE_DIRECTORY", str(pytester.path / "before"))
    pytester.makepyfile(f"""
        from hypothesis import settings
        from hypothesis.configuration import storage_directory

        def test_profile(pytestconfig):
            assert (settings.default.max_examples, settings.default.deadline, settings.default.database) == ({examples}, None, None)
            folder = pytestconfig.rootpath / "before" if {bool(options)} else pytestconfig.cache.mkdir("hypothesis")
            assert storage_directory(intent_to_write=False).path == folder
    """)
    arguments = ["--disable-plugin-autoload", "-p", "hypothesispytest", "-p", "rasm.testing.plugin", f"--hypothesis-profile={profile}", *options]
    session = dedent(f"""
        import pytest
        from hypothesis.configuration import storage_directory

        before = storage_directory(intent_to_write=False).path
        status = pytest.main({arguments!r})
        assert storage_directory(intent_to_write=False).path == before
        raise SystemExit(status)
    """)
    run = pytester.runpython_c(session)
    run.assert_outcomes(passed=1)
    assert run.ret == pytest.ExitCode.OK


@pytest.mark.parametrize(
    "arguments, conftest, installed, outcomes",
    [
        pytest.param(("-p", "rasm_testing"), "", True, {"passed": 1}, id="entry-point"),
        pytest.param(("-p", "rasm.testing.plugin"), "", True, {"passed": 1}, id="module"),
        pytest.param((), "pytest_plugins = ('rasm.testing.plugin',)", True, {"passed": 1}, id="conftest"),
        pytest.param(("-p", "rasm_testing", "-p", "no:rasm.testing.ocio"), "", True, {"errors": 1}, id="blocked"),
        pytest.param(("-p", "rasm_testing"), "", False, {"errors": 1}, id="package-absent"),
    ],
)
def test_the_fixtures_of_an_extra_load_where_its_package_is_installed(pytester: pytest.Pytester, arguments: tuple[str, ...], conftest: str, outcomes: dict[str, int], *, installed: bool) -> None:
    """A session gets them however it names the plugin, runs without a package it lacks, and can leave them out."""
    if installed:
        _install_binding(pytester)
    pytester.makeconftest(conftest)
    pytester.makepyfile("def test_config(ocio_config): pass")
    pytester.runpytest_subprocess("--disable-plugin-autoload", *arguments).assert_outcomes(**outcomes)


@pytest.mark.parametrize("hosted, name", [(False, "ocio://default"), (True, "active in Blender")], ids=["standalone", "blender"])
def test_a_session_reads_one_configuration_whose_edits_blender_never_sees(pytester: pytest.Pytester, name: str, *, hosted: bool) -> None:
    """Inside Blender a session takes a copy of the active one, and elsewhere the one OpenColorIO brings."""
    _install_binding(pytester)
    pytester.makepyfile(f"""
        import sys
        from types import ModuleType

        import PyOpenColorIO

        sys.modules["bpy"] = ModuleType("bpy") if {hosted} else None

        def test_source(ocio_config):
            assert (ocio_config.name, PyOpenColorIO.read) == ({name!r}, [{name!r}])

        def test_edit(ocio_config, monkeypatch):
            monkeypatch.setattr(ocio_config, "name", "edited")
            assert (PyOpenColorIO.active.name, PyOpenColorIO.read) == ("active in Blender", [{name!r}])
    """)
    pytester.runpytest_subprocess("--disable-plugin-autoload", "-p", "rasm.testing.plugin").assert_outcomes(passed=2)
