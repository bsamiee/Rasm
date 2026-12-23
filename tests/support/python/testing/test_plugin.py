"""Pytest plugin discovery and Hypothesis configuration."""

from textwrap import dedent

import pytest

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize(
    "profile, examples, cache_options",
    [
        pytest.param("default", 40, (), id="default-cache"),
        pytest.param("thorough", 250, (), id="thorough-cache"),
        pytest.param("thorough", 250, ("-p", "no:cacheprovider"), id="thorough-without-cache"),
    ],
)
def test_hypothesis_profiles_and_storage(pytester: pytest.Pytester, monkeypatch: pytest.MonkeyPatch, profile: str, examples: int, cache_options: tuple[str, ...]) -> None:
    """Hypothesis selects the requested profile and restores storage after pytest exits."""
    storage = pytester.path / "hypothesis-storage"
    monkeypatch.setenv("HYPOTHESIS_STORAGE_DIRECTORY", str(storage))
    pytester.makepyfile(f"""
        from hypothesis import settings
        from hypothesis.configuration import storage_directory

        def test_profile(pytestconfig):
            assert settings.get_current_profile_name() == {profile!r}
            assert settings.default.max_examples == {examples}
            assert settings.default.deadline is None
            assert settings.default.database is None
            cache = getattr(pytestconfig, "cache", None)
            expected = pytestconfig.rootpath / "hypothesis-storage" if cache is None else cache.mkdir("hypothesis")
            assert (cache is None) == {bool(cache_options)!r}
            assert storage_directory(intent_to_write=False).path == expected
    """)
    args = ["--disable-plugin-autoload", "-p", "hypothesispytest", "-p", "rasm.testing.plugin", f"--hypothesis-profile={profile}", *cache_options]
    run = pytester.runpython_c(
        dedent(f"""
        import pytest
        from hypothesis.configuration import storage_directory

        previous = storage_directory(intent_to_write=False).path
        exit_code = pytest.main({args!r})
        assert storage_directory(intent_to_write=False).path == previous
        raise SystemExit(exit_code)
    """)
    )
    assert run.ret == pytest.ExitCode.OK
    run.assert_outcomes(passed=1)


@pytest.mark.parametrize(
    "args, conftest_plugins, expected",
    [
        pytest.param(("--fixture-probe=yes",), (), "yes", id="autoload"),
        pytest.param(("--disable-plugin-autoload",), (), None, id="autoload-disabled"),
        pytest.param(("--disable-plugin-autoload", "-p", "rasm_testing", "--fixture-probe=yes"), (), "yes", id="base-entry-point"),
        pytest.param(("--disable-plugin-autoload", "-p", "rasm.testing.plugin", "-p", "available"), (), "default", id="explicit-module"),
        pytest.param(("--disable-plugin-autoload", "-p", "rasm_testing"), ("available",), "default", id="explicit-conftest-plugin"),
        pytest.param(("--disable-plugin-autoload",), ("rasm.testing.plugin",), "default", id="late-base-plugin"),
        pytest.param(("--disable-plugin-autoload", "-p", "rasm_testing", "-p", "no:available_fixture"), (), None, id="blocked-entry-point"),
        pytest.param(("--disable-plugin-autoload", "-p", "rasm_testing", "-p", "no:available"), (), None, id="blocked-module"),
    ],
)
def test_optional_plugins_respect_installed_requirements(
    pytester: pytest.Pytester, monkeypatch: pytest.MonkeyPatch, args: tuple[str, ...], conftest_plugins: tuple[str, ...], expected: str | None
) -> None:
    """Pytest loads eligible fixtures once and skips unavailable or blocked plugins."""
    monkeypatch.delenv("PYTEST_DISABLE_PLUGIN_AUTOLOAD", raising=False)
    monkeypatch.delenv("PYTEST_PLUGINS", raising=False)
    metadata = pytester.path / "rasm_testing-1.0.dist-info"
    metadata.mkdir()
    (metadata / "METADATA").write_text(
        """Metadata-Version: 2.4
Name: rasm-testing
Version: 1.0
Provides-Extra: available
Provides-Extra: absent
Provides-Extra: incompatible
Provides-Extra: gated
Requires-Dist: hypothesis>=6; extra == "available"
Requires-Dist: fixture-probe-missing; extra == "available" and python_version < "3"
Requires-Dist: fixture-probe-missing; extra == "absent"
Requires-Dist: hypothesis<1; extra == "incompatible"
Requires-Dist: hypothesis; extra == "gated" and python_version < "3"
""",
        encoding="utf-8",
    )
    (metadata / "entry_points.txt").write_text(
        """[pytest11]
rasm_testing = rasm.testing.plugin

[pytest11.optional]
available_fixture = available
absent_fixture = absent
incompatible_fixture = incompatible
gated_fixture = gated
""",
        encoding="utf-8",
    )
    if conftest_plugins:
        pytester.makeconftest(f"pytest_plugins = {conftest_plugins!r}")
    pytester.makepyfile(
        available="""
        import pytest

        def pytest_addoption(parser):
            parser.addoption("--fixture-probe", default="default")

        @pytest.fixture
        def available_probe(pytestconfig):
            return pytestconfig.getoption("--fixture-probe")
        """,
        test_optional=f"""
        import pytest

        def test_optional(request):
            expected = {expected!r}
            if expected is None:
                with pytest.raises(pytest.FixtureLookupError, match="available_probe"):
                    request.getfixturevalue("available_probe")
            else:
                assert request.getfixturevalue("available_probe") == expected
        """,
    )
    pytester.runpytest_subprocess(*args).assert_outcomes(passed=1)
