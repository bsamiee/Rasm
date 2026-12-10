"""OCIO configuration authoring: view transform, display, look, and file-rule rows merged into a base config, archived, or installed."""

from collections.abc import Callable
import copy
from functools import partial, reduce
import pathlib
from typing import Self

from expression import Ok, option
import msgspec
import PyOpenColorIO

from rasm_imaging._color.luts import LutFormat
from rasm_imaging._color.processors import called, processor
from rasm_records import accumulated, committed, content_hash, files_copied, Outcome, paired

# --- [MODELS] ---------------------------------------------------------------------------


class ConfigBuild(msgspec.Struct, frozen=True, kw_only=True):
    """View transform, display, look, and file-rule rows and source config files merged into base config, base roles and colorspaces preferred by default."""

    @staticmethod
    def merging() -> PyOpenColorIO.ConfigMergingParameters:
        """Returns merge parameters preferring base roles and colorspaces."""
        parameters = PyOpenColorIO.ConfigMergingParameters.Create()
        parameters.setRoles(PyOpenColorIO.ConfigMergingParameters.STRATEGY_PREFER_BASE)
        parameters.setColorspaces(PyOpenColorIO.ConfigMergingParameters.STRATEGY_PREFER_BASE)
        return parameters

    view_transforms: tuple[PyOpenColorIO.ViewTransform, ...] = ()
    displays: tuple[PyOpenColorIO.ColorSpace, ...] = ()
    looks: tuple[PyOpenColorIO.Look, ...] = ()
    inactive: frozenset[str] = frozenset()
    file_rules: PyOpenColorIO.FileRules = msgspec.field(default_factory=PyOpenColorIO.FileRules)
    luts: tuple[pathlib.Path, ...] = ()
    sources: tuple[pathlib.Path, ...] = ()
    merge: PyOpenColorIO.ConfigMergingParameters = msgspec.field(default_factory=merging)

    def absorbed(self, base: PyOpenColorIO.Config) -> Outcome[PyOpenColorIO.Config]:
        """Merges every source config file into `base`, its search paths absolute for reads in place.

        Returns:
            Merged config, or `FAILED` fault.
        """
        return called(lambda: reduce(partial(_absorbed, self.merge), ((PyOpenColorIO.Config.CreateFromFile(str(path)), path.parent) for path in self.sources), base), self.sources)

    def keeping(self, base: PyOpenColorIO.Config, prior: PyOpenColorIO.Config) -> Outcome[Self]:
        """Adds the view transforms an earlier merged config holds that neither `base` nor the build names, in their earlier order, each resolved into the operations its processor runs so no file it read stays referenced.

        Returns:
            Build, or `FAILED` faults of an earlier transform that no longer resolves.
        """
        held = frozenset(base.getViewTransformNames())
        own = frozenset(view.getName() for view in self.view_transforms)

        def resolved(view: PyOpenColorIO.ViewTransform) -> Outcome[PyOpenColorIO.ViewTransform]:
            copied = copy.deepcopy(view)
            return accumulated(
                processor(prior, transform).map(PyOpenColorIO.Processor.createGroupTransform).map(partial(copied.setTransform, direction=direction))
                for direction in PyOpenColorIO.ViewTransformDirection.__members__.values()
                for transform in option.of_optional(view.getTransform(direction)).to_list()
            ).map(lambda _: copied)

        return accumulated(Ok(view) if view.getName() in own else resolved(view) for view in prior.getViewTransforms() if view.getName() not in held).map(
            lambda kept: msgspec.structs.replace(self, view_transforms=tuple({view.getName(): view for view in (*kept, *self.view_transforms)}.values()))
        )

    def staged(self, base: PyOpenColorIO.Config, stage: pathlib.Path) -> Outcome[PyOpenColorIO.Config]:
        """Merges rows into `base` with base files, LUT folders, and generated CLF tables staged in `stage`.

        Returns:
            Merged config, or `FAILED` and `UNWRITABLE` faults.
        """
        stage = stage.absolute()
        clf = next(row for row in LutFormat.writable() if row.extension == "clf")

        def tabled(transform: PyOpenColorIO.Transform) -> tuple[PyOpenColorIO.Transform, tuple[tuple[str, str], ...]]:
            match transform:
                case PyOpenColorIO.GroupTransform():
                    children = tuple(map(tabled, transform))
                    group = PyOpenColorIO.GroupTransform([child for child, _ in children], direction=transform.getDirection())
                    group.getFormatMetadata().setName(transform.getFormatMetadata().getName())
                    return group, tuple(text for _, texts in children for text in texts)
                case PyOpenColorIO.Lut1DTransform() | PyOpenColorIO.Lut3DTransform():
                    text = PyOpenColorIO.GroupTransform([transform], direction=transform.getDirection()).write(clf.name, base)
                    name = f"{content_hash(type(self), text).hex()}.{clf.extension}"
                    return PyOpenColorIO.FileTransform(src=name, interpolation=transform.getInterpolation(), direction=transform.getDirection()), ((name, text),)
                case _:
                    return transform, ()

        def authored() -> tuple[PyOpenColorIO.Config, tuple[tuple[str, str], ...]]:
            scene = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_SCENE, name="ACES2065-1")
            display = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_DISPLAY, name="CIE-XYZ-D65")
            displays, views, looks, rules = copy.deepcopy((self.displays, self.view_transforms, self.looks, self.file_rules))
            slots: tuple[tuple[PyOpenColorIO.Transform, Callable[[PyOpenColorIO.Transform], None]], ...] = (
                *((space.getTransform(side), partial(space.setTransform, direction=side)) for space in displays for side in PyOpenColorIO.ColorSpaceDirection.__members__.values()),
                *((view.getTransform(side), partial(view.setTransform, direction=side)) for view in views for side in PyOpenColorIO.ViewTransformDirection.__members__.values()),
                *(slot for look in looks for slot in ((look.getTransform(), look.setTransform), (look.getInverseTransform(), look.setInverseTransform))),
            )
            tables = tuple((write, *tabled(held)) for transform, write in slots for held in option.of_optional(transform).to_list())
            for write, table, _ in tables:
                write(table)
            given = base.getFileRules()
            rules.setDefaultRuleColorSpace(given.getColorSpace(given.getIndexForRule(PyOpenColorIO.DEFAULT_RULE_NAME)))
            rows = PyOpenColorIO.Config()
            rows.setVersion(base.getMajorVersion(), base.getMinorVersion())
            rows.setDefaultViewTransformName(base.getDefaultViewTransformName())
            rows.setFileRules(rules)
            for path in (".", *(folder.name for folder in self.luts)):
                rows.addSearchPath(path)
            for space in (scene, display, *displays):
                rows.addColorSpace(space)
            rows.setRole(PyOpenColorIO.ROLE_INTERCHANGE_SCENE, scene.getName())
            rows.setRole(PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY, display.getName())
            for view in views:
                rows.addViewTransform(view)
            for look in looks:
                rows.addLook(look)
            return rows, tuple(text for _, _, texts in tables for text in texts)

        def merged(rows: PyOpenColorIO.Config, sources: tuple[PyOpenColorIO.Config, ...]) -> PyOpenColorIO.Config:
            config = PyOpenColorIO.ConfigMergingHelpers.MergeConfigs(self.merge, reduce(partial(_absorbed, self.merge), ((source, pathlib.Path()) for source in sources), base), rows)
            built = tuple(space.getName() for space in self.displays)
            names = tuple(view.getName() for view in self.view_transforms)
            for name in names:
                config.addSharedView(name, name, PyOpenColorIO.OCIO_VIEW_USE_DISPLAY_NAME)
            for display in dict.fromkeys((*config.getDisplaysAll(), *built)):
                for name in names if option.of_optional(config.getColorSpace(display)).is_some() else ():
                    config.addDisplaySharedView(display, name)
            for name in built if config.getActiveDisplays() else ():
                config.addActiveDisplay(name)
            for name in names if config.getActiveViews() else ():
                config.addActiveView(name)
            separator = config.getFamilySeparator()
            inactive = tuple(f"{family}{separator}" for family in self.inactive)
            config.setInactiveColorSpaces(
                ", ".join(
                    space.getName()
                    for space in config.getColorSpaces(PyOpenColorIO.SEARCH_REFERENCE_SPACE_ALL, PyOpenColorIO.COLORSPACE_ALL)
                    if config.isInactiveColorSpace(space.getName()) or f"{space.getFamily()}{separator}".startswith(inactive)
                )
            )
            config.setWorkingDir(str(stage))
            return config

        return paired(called(authored, stage), accumulated(called(PyOpenColorIO.Config.CreateFromFile, path, str(path)) for path in self.sources)).bind(
            lambda held: paired(
                called(merged, stage, held[0][0], held[1]),
                files_copied((
                    *((pathlib.Path(working), stage) for working in (base.getWorkingDir(),) if working),
                    *((folder, stage / folder.name) for folder in self.luts),
                    *((path.parent / folder, stage / folder) for path, source in zip(self.sources, held[1], strict=True) for folder in source.getSearchPaths()),
                )),
                accumulated(committed(stage / name, text.encode()) for name, text in dict(held[0][1]).items()),
            ).map(lambda parts: parts[0])
        )

    def archived(self, base: PyOpenColorIO.Config, path: pathlib.Path) -> Outcome[pathlib.Path]:
        """Stages rows merged into `base` and atomically publishes them as an OCIO archive at `path`.

        Returns:
            Published path, or `FAILED` and `UNWRITABLE` faults.
        """
        return committed(path, lambda stage: self.staged(base, stage.parent).bind(lambda config: called(config.archive, path, str(stage))))

    def installed(self, base: PyOpenColorIO.Config, folder: pathlib.Path) -> Outcome[pathlib.Path]:
        """Replaces `folder` whole with rows merged into `base` and their files.

        Returns:
            Installed config path, or `FAILED` and `UNWRITABLE` faults.
        """
        name = f"{PyOpenColorIO.OCIO_CONFIG_DEFAULT_NAME}{PyOpenColorIO.OCIO_CONFIG_DEFAULT_FILE_EXT}"
        return committed(folder, lambda stage: self.staged(base, stage).bind(lambda config: committed(stage / name, config.serialize().encode()))).map(lambda installed: installed / name)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _absorbed(merge: PyOpenColorIO.ConfigMergingParameters, base: PyOpenColorIO.Config, entry: tuple[PyOpenColorIO.Config, pathlib.Path], /) -> PyOpenColorIO.Config:
    """Merges an entry's source config into `base` after stating the interchange role it lacks, its reference space named in `base`, and appends its search paths under the entry's folder."""
    source, folder = entry
    interchange = base.getCanonicalName(PyOpenColorIO.ROLE_INTERCHANGE_SCENE)
    source.addColorSpace(PyOpenColorIO.ColorSpace(name=interchange, toReference=base.getProcessor(interchange, source.getCanonicalName(PyOpenColorIO.ROLE_REFERENCE)).createGroupTransform()))
    source.setRole(PyOpenColorIO.ROLE_INTERCHANGE_SCENE, interchange)
    merged = PyOpenColorIO.ConfigMergingHelpers.MergeConfigs(merge, base, source)
    for path in source.getSearchPaths():
        merged.addSearchPath(str(folder / path))
    return merged


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ConfigBuild"]
