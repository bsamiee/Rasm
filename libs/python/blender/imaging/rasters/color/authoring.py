"""OCIO 2.5 configuration authoring: view transform, display, look, and file-rule rows merged via `ConfigMergingHelpers` while preserving `interop_id`."""

import copy
from functools import partial, reduce
from itertools import product
import pathlib
from typing import Final, Self

from expression import option
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import PyOpenColorIO

from rasm.rasters.color.processors import all_spaces, ocio_call, processor
from rasm.rasters.files.luts import LutFormat
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.files import atomic_write, copy_files
from rasm.records.hashes import content_hash

# --- [VALUES] ---------------------------------------------------------------------------

_CONFIG: Final = PyOpenColorIO.OCIO_CONFIG_DEFAULT_NAME + PyOpenColorIO.OCIO_CONFIG_DEFAULT_FILE_EXT

# --- [TYPES] ----------------------------------------------------------------------------


class ConfigBuild(msgspec.Struct, frozen=True, kw_only=True):
    """View transform, display, look, and file-rule rows and source config files merged into an OCIO 2.5 config, base roles and colorspaces preferred by default."""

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
        """Merges every source config file into `base`, its search paths absolute for reads in place, preserving `interop_id` and emitting version 2.5.

        Returns:
            Merged config, or `FAILED` fault.
        """

        def built() -> PyOpenColorIO.Config:
            merged = reduce(self._absorbed, ((PyOpenColorIO.Config.CreateFromFile(str(path)), path.parent) for path in self.sources), copy.deepcopy(base))
            merged.upgradeToLatestVersion()
            return merged

        return ocio_call(built, self.sources)

    def _absorbed(self, base: PyOpenColorIO.Config, entry: tuple[PyOpenColorIO.Config, pathlib.Path], /) -> PyOpenColorIO.Config:
        """Supply the source's interchange role and rebase its search paths."""
        source, folder = entry
        identifiers = _interop_ids(base, source)
        interchange = base.getCanonicalName(PyOpenColorIO.ROLE_INTERCHANGE_SCENE)
        source.addColorSpace(
            PyOpenColorIO.ColorSpace(
                name=interchange,
                toReference=base.getProcessor(interchange, source.getCanonicalName(PyOpenColorIO.ROLE_REFERENCE)).createGroupTransform(),
                interopID=option.of_optional(base.getColorSpace(interchange)).map(PyOpenColorIO.ColorSpace.getInteropID).default_value(""),
            )
        )
        source.setRole(PyOpenColorIO.ROLE_INTERCHANGE_SCENE, interchange)
        merged = PyOpenColorIO.ConfigMergingHelpers.MergeConfigs(self.merge, base, source)
        _restore_interop_ids(merged, identifiers)
        seq.iter(merged.addSearchPath)(str(folder / path) for path in source.getSearchPaths())
        return merged

    def keeping(self, base: PyOpenColorIO.Config, prior: PyOpenColorIO.Config) -> Outcome[Self]:
        """Adds the view transforms an earlier merged config holds that neither `base` nor the build names, in their earlier order, each resolved into the operations its processor runs so no file it read stays referenced.

        Returns:
            Build, or `FAILED` faults of an earlier transform that no longer resolves.
        """
        held = frozenset(base.getViewTransformNames())
        own = {view.getName(): view for view in self.view_transforms}
        kept = {name: view if name in own else copy.deepcopy(view) for view in prior.getViewTransforms() if (name := view.getName()) not in held}
        return accumulated(
            processor(prior, transform).map(PyOpenColorIO.Processor.createGroupTransform).map(partial(view.setTransform, direction=direction))
            for name, view in kept.items()
            if name not in own
            for direction in PyOpenColorIO.ViewTransformDirection.__members__.values()
            for transform in option.of_optional(view.getTransform(direction)).to_list()
        ).map(lambda _: msgspec.structs.replace(self, view_transforms=tuple((kept | own).values())))

    def staged(self, base: PyOpenColorIO.Config, stage: pathlib.Path) -> Outcome[PyOpenColorIO.Config]:
        """Merges rows into `base` with base files, LUT folders, and generated CLF tables staged in `stage`, emitting OCIO 2.5 and preserving `interop_id`.

        Returns:
            Merged config, or `FAILED` and `UNWRITABLE` faults.
        """
        clf = LutFormat.clf()

        def tabled(transform: PyOpenColorIO.Transform) -> tuple[PyOpenColorIO.Transform, tuple[tuple[str, str], ...]]:
            match transform:
                case PyOpenColorIO.GroupTransform():
                    children = tuple(map(tabled, transform))
                    group = PyOpenColorIO.GroupTransform([child for child, _ in children], direction=transform.getDirection())
                    copy_metadata(transform.getFormatMetadata(), group.getFormatMetadata())
                    return group, tuple(text for _, texts in children for text in texts)
                case PyOpenColorIO.Lut1DTransform() | PyOpenColorIO.Lut3DTransform():
                    direction = transform.getDirection()
                    forward = copy.deepcopy(transform)
                    forward.setDirection(PyOpenColorIO.TRANSFORM_DIR_FORWARD)
                    text = PyOpenColorIO.GroupTransform([forward]).write(clf.name, base)
                    name = f"{content_hash(type(self), text).hex()}.{clf.extension}"
                    return PyOpenColorIO.FileTransform(src=name, interpolation=transform.getInterpolation(), direction=direction), ((name, text),)
                case _:
                    return transform, ()

        def authored() -> tuple[PyOpenColorIO.Config, tuple[tuple[str, str], ...]]:
            scene_interop = option.of_optional(base.getColorSpace(PyOpenColorIO.ROLE_INTERCHANGE_SCENE)).map(PyOpenColorIO.ColorSpace.getInteropID).filter(bool).default_value("lin_ap0_scene")
            display_interop = option.of_optional(base.getColorSpace(PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY)).map(PyOpenColorIO.ColorSpace.getInteropID).filter(bool).default_value("")
            scene = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_SCENE, name="ACES2065-1", interopID=scene_interop)
            display = PyOpenColorIO.ColorSpace(PyOpenColorIO.REFERENCE_SPACE_DISPLAY, name="CIE-XYZ-D65", interopID=display_interop)
            displays, views, looks, rules = copy.deepcopy((self.displays, self.view_transforms, self.looks, self.file_rules))
            tables = tuple(
                (write, *tabled(held))
                for maybe, write in (
                    *((space.getTransform(side), partial(space.setTransform, direction=side)) for space in displays for side in PyOpenColorIO.ColorSpaceDirection.__members__.values()),
                    *((view.getTransform(side), partial(view.setTransform, direction=side)) for view in views for side in PyOpenColorIO.ViewTransformDirection.__members__.values()),
                    *(slot for look in looks for slot in ((look.getTransform(), look.setTransform), (look.getInverseTransform(), look.setInverseTransform))),
                )
                for held in option.of_optional(maybe).to_list()
            )
            seq.iter(lambda row: row[0](row[1]))(tables)
            given = base.getFileRules()
            rules.setDefaultRuleColorSpace(given.getColorSpace(given.getIndexForRule(PyOpenColorIO.DEFAULT_RULE_NAME)))
            rows = PyOpenColorIO.Config()
            rows.setDefaultViewTransformName(base.getDefaultViewTransformName())
            rows.setFileRules(rules)
            seq.iter(rows.addSearchPath)((".", *(folder.name for folder in self.luts)))
            seq.iter(rows.addColorSpace)((scene, display, *displays))
            rows.setRole(PyOpenColorIO.ROLE_INTERCHANGE_SCENE, scene.getName())
            rows.setRole(PyOpenColorIO.ROLE_INTERCHANGE_DISPLAY, display.getName())
            seq.iter(rows.addViewTransform)(views)
            seq.iter(rows.addLook)(looks)
            return rows, tuple(text for _, _, texts in tables for text in texts)

        def merged(rows: PyOpenColorIO.Config, sources: tuple[PyOpenColorIO.Config, ...]) -> PyOpenColorIO.Config:
            identifiers = _interop_ids(base, *sources, rows)
            absorbed = reduce(self._absorbed, ((source, pathlib.Path()) for source in sources), base)
            config = PyOpenColorIO.ConfigMergingHelpers.MergeConfigs(self.merge, absorbed, rows)
            config.upgradeToLatestVersion()
            _restore_interop_ids(config, identifiers)
            built = tuple(space.getName() for space in self.displays)
            names = tuple(view.getName() for view in self.view_transforms)
            seq.iter(lambda name: config.addSharedView(name, name, PyOpenColorIO.OCIO_VIEW_USE_DISPLAY_NAME))(names)
            seq.iter(lambda row: config.addDisplaySharedView(row[0], row[1]))(product(filter(config.getColorSpace, dict.fromkeys((*config.getDisplaysAll(), *built))), names))
            seq.iter(config.addActiveDisplay)(built if config.getActiveDisplays() else ())
            seq.iter(config.addActiveView)(names if config.getActiveViews() else ())
            separator = config.getFamilySeparator()
            inactive = tuple(f"{family}{separator}" for family in self.inactive)
            config.setInactiveColorSpaces(
                ", ".join(space.getName() for space in all_spaces(config) if config.isInactiveColorSpace(space.getName()) or f"{space.getFamily()}{separator}".startswith(inactive))
            )
            config.setWorkingDir(str(stage.absolute()))
            return config

        @catch(exception=OSError)
        def copies(configs: tuple[PyOpenColorIO.Config, ...]) -> tuple[tuple[pathlib.Path, pathlib.Path], ...]:
            folders = (
                *((pathlib.Path(working), stage) for working in (base.getWorkingDir(),) if working),
                *((folder, stage / folder.name) for folder in self.luts),
                *((path.parent / folder, stage / folder) for path, source in zip(self.sources, configs, strict=True) for folder in source.getSearchPaths()),
            )
            return tuple(
                pair for source, target in folders for pair in (((entry, target / entry.name) for entry in source.iterdir() if entry.name != _CONFIG) if target == stage else ((source, target),))
            )

        return combined(ocio_call(authored, stage), accumulated(ocio_call(PyOpenColorIO.Config.CreateFromFile, path, str(path)) for path in self.sources)).bind(
            lambda authored_parts, configs: combined(
                ocio_call(merged, stage, authored_parts[0], configs),
                copies(configs).map_error(partial(Fault.of, Reason.UNWRITABLE, stage)).bind(copy_files),
                accumulated(atomic_write(stage / name, text.encode()) for name, text in dict(authored_parts[1]).items()),
            ).map(lambda config, *_: config)
        )

    def archived(self, base: PyOpenColorIO.Config, path: pathlib.Path) -> Outcome[pathlib.Path]:
        """Stages rows merged into `base` and atomically publishes them as an OCIO 2.5 archive at `path`.

        Returns:
            Published path, or `FAILED` and `UNWRITABLE` faults.
        """
        return atomic_write(path, lambda stage: self.staged(base, stage.parent).bind(lambda config: ocio_call(config.archive, path, str(stage))))

    def installed(self, base: PyOpenColorIO.Config, folder: pathlib.Path) -> Outcome[pathlib.Path]:
        """Replaces `folder` whole with rows merged into `base` and their files.

        Returns:
            Installed config path, or `FAILED` and `UNWRITABLE` faults.
        """
        return atomic_write(folder, lambda stage: self.staged(base, stage).bind(lambda config: atomic_write(stage / _CONFIG, config.serialize().encode()))).map(lambda installed: installed / _CONFIG)


# --- [OPERATIONS] -----------------------------------------------------------------------


def copy_metadata(source: PyOpenColorIO.FormatMetadata, target: PyOpenColorIO.FormatMetadata) -> None:
    def copied(child: PyOpenColorIO.FormatMetadata) -> None:
        index = len(target.getChildElements())
        target.addChildElement(child.getElementName(), child.getElementValue())
        copy_metadata(child, target.getChildElements()[index])

    seq.iter(lambda key: target.__setitem__(key, source[key]))(source)
    seq.iter(copied)(source.getChildElements())


def _interop_ids(*sources: PyOpenColorIO.Config) -> dict[str, str]:
    """Capture interop IDs before a merge, earlier configurations taking precedence."""
    return {space.getName(): identifier for source in reversed(sources) for space in all_spaces(source) if (identifier := space.getInteropID())}


def _restore_interop_ids(config: PyOpenColorIO.Config, identifiers: dict[str, str]) -> None:
    missing = tuple((space, identifier) for space in all_spaces(config) if not space.getInteropID() and (identifier := identifiers.get(space.getName())) is not None)
    for space, identifier in missing:
        updated = copy.deepcopy(space)
        updated.setInteropID(identifier)
        config.addColorSpace(updated)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ConfigBuild"]
