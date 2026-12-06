# [TESTING]

pytest suites of the Python packages Nx runs.

## [01]-[PRINCIPLES]

Rules every pytest suite follows:
- Test projects are virtual uv members under `tests/` at their source's path, never built or published
- Tests import packages by import name through the editable install, as a consumer reads them
- One `[tool.pytest]` table in root `pyproject.toml` configures every suite, as pytest takes the first config above its path arguments and merges none
- Shared fixtures live in `tests/support/python`. The rendering suite loads its loopback HTTP fixtures from its own `conftest.py`

## [02]-[CONFIGURATION]

Effects of root `[tool.pytest]` options:
- `strict = true` enables every strictness option of the installed pytest, later ones included, and `uv.lock` pins pytest
- `pytest-timeout` fails tests that exceed `timeout`. `pytest-socket` blocks network connections unless a test enables them and permits Unix-domain sockets
- `randomly` shuffles test order per run and prints the `--randomly-seed` value that reruns it
- `cache_dir = ".cache/pytest"` holds the cache of runs `@rasm/nx-uv` does not start
- Plugins `-p` names that pytest cannot find exit with code 4
- `rootdir` sets node ids and the cache folder and never changes `sys.path`
- Each uv workspace declares the plugins in its `test` group

## [03]-[IMPORT_MODE]

Module names `--import-mode=importlib` assigns:
- `importlib` mode names a test module from its package chain, else from its path relative to `rootdir`
- Test modules in folders that are not packages keep same-named files of different members apart in one session
- Package-named test folders give members one shared module name, and `pytest` returns the first module under it
- Rootdir-relative names starting with an importable package's name make `pytest` import their test folder as the package
- Test modules cannot import each other, and helpers sit in an importable package

## [04]-[RUNS]

- `pnpm nx run rasm-imaging-tests:test--pytest` runs a standalone Python suite in its locked uv workspace. Pytest reports an error when collection yields zero cases
- `pnpm nx run rasm-extension-tests:test--blender` and `pnpm nx run rasm-darkroom-tests:test--blender` build and install the extension archive in isolated Blender processes and run `case_*.py` probes
- `pnpm nx run rasm-extension-tests:test--blender-ui` runs `ui_*.py` probes in a visible Blender window. Blender targets print the artifact folder with the JUnit report and Blender output
- `pnpm nx run rasm-darkroom-tests:bench--blender` measures `bench_*.py` cases inside Blender
- Imaging probes select the standalone dependencies with `uv run --locked --only-group imaging python <script>` from the repository root

## [05]-[BENCHMARKS]

`pnpm nx run rasm-imaging-tests:bench--pytest` runs `bench_*.py` files in the locked `bench` environment. Each run saves numbered JSON files by interpreter and platform under `.artifacts/pytest-benchmark/rasm-imaging-tests/`. Reports include the commit, working tree status, CPU, Python version, and timing statistics in seconds.

Pass pytest-benchmark options after `--` on the individual target. Use `--benchmark-storage` to pick a different history directory, `--benchmark-save` to name a run, and `--benchmark-save-data` to include every sample. [pytest-benchmark options](https://pytest-benchmark.readthedocs.io/en/v5.3.1/usage.html)

```sh
pnpm nx run rasm-imaging-tests:bench--pytest -- --benchmark-storage="$ARTIFACTS_DIR/pytest-benchmark/rasm-imaging-tests" --benchmark-save=baseline --benchmark-save-data
```

List or compare saved results from the repository root. Pass the run numbers printed by `list` to `compare --between=mean` to compare matching cases across runs on the same machine.

```sh
uv run --project libs/python/blender --locked --no-active --isolated --only-group bench \
  pytest-benchmark --storage "$ARTIFACTS_DIR/pytest-benchmark/rasm-imaging-tests" list
uv run --project libs/python/blender --locked --no-active --isolated --only-group bench \
  pytest-benchmark --storage "$ARTIFACTS_DIR/pytest-benchmark/rasm-imaging-tests" compare --between=mean 0001 0002
```
