use core::{convert, iter};
use std::borrow::Cow;
use std::collections::{BTreeSet, HashMap};

use color::{AlphaColor, Rgba8, Srgb};
use data_encoding::{HEXLOWER, HEXUPPER, HEXUPPER_PERMISSIVE};
use imagesize::{ImageError, ImageType};
use itertools::{Either, EitherOrBoth, Itertools as _};
use nalgebra::{Isometry3, Point3, Translation3, Unit, UnitQuaternion, Vector3};
use nonempty_collections::NEVec;
use rasm_drawing::{PositiveLength, PositiveLengthError};
use sha2::{Digest as _, Sha256};
use strum::VariantArray as _;
use typed_floats::tf64::StrictlyPositiveFinite;
use uom::ConstZero as _;
use uom::si::angle::degree;
use uom::si::f64::{Angle, Length};
use uom::si::length::meter;
use validated::Validated;
use xot::Node;
use zip::CompressionMethod;

use crate::markup::REFERENCE;
use crate::xml::{AndThen as _, Codec, Reader, Simple, Writer, codec, holds_text, named, sides};
use crate::{Alphabet, BcfError, Constraint, IfcGuid, Text};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, strum::IntoStaticStr, strum::VariantArray)]
pub enum ViewSetupHint {
    #[strum(serialize = "SpacesVisible")]
    Spaces,
    #[strum(serialize = "SpaceBoundariesVisible")]
    SpaceBoundaries,
    #[strum(serialize = "OpeningsVisible")]
    Openings,
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ORTHOGONAL_CAMERA: &str = "OrthogonalCamera";
const PERSPECTIVE_CAMERA: &str = "PerspectiveCamera";
const ASPECT_RATIO: &str = "AspectRatio";
const AXES: [&str; 3] = ["X", "Y", "Z"];
const CAMERA: [&str; 3] = ["CameraViewPoint", "CameraDirection", "CameraUpVector"];
const BITMAP: [&str; 3] = ["Location", "Normal", "Up"];
const VIEW_TO_WORLD_SCALE: &str = "ViewToWorldScale";
const FIELD_OF_VIEW: &str = "FieldOfView";
const COMPONENT: &str = "Component";
const COMPONENTS: &str = "Components";
const IFC_GUID: &str = "IfcGuid";
const AUTHORING_TOOL_ID: &str = "AuthoringToolId";
const HEIGHT: &str = "Height";

// --- [MODELS] --------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
pub struct Visualization {
    pub components: Components,
    pub camera: Camera,
    pub lines: Vec<Line>,
    pub clipping_planes: Vec<ClippingPlane>,
    pub bitmaps: Vec<Bitmap>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Camera {
    pub placement: Isometry3<f64>,
    pub projection: Projection,
    pub aspect_ratio: StrictlyPositiveFinite,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Projection {
    Orthogonal(PositiveLength),
    Perspective(FieldOfView),
}

#[nutype::nutype(
    validate(
        with = |angle: &Angle| -> Result<(), BcfError> {
            (*angle > Angle::ZERO && *angle < Angle::HALF_TURN).ok_or(BcfError::Constrained(Constraint::FieldOfView(angle.get::<degree>())))
        },
        error = BcfError
    ),
    derive(Debug, Clone, Copy, PartialEq, PartialOrd, AsRef, Deref, TryFrom, Into)
)]
pub struct FieldOfView(Angle);

#[derive(Debug, Clone, PartialEq, Default)]
pub struct Components {
    pub selection: Vec<Component>,
    pub visibility: Option<Visibility>,
    pub coloring: Vec<Coloring>,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Visibility {
    pub default: bool,
    pub view_setup_hints: BTreeSet<ViewSetupHint>,
    pub exceptions: Vec<Component>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Coloring {
    pub color: AlphaColor<Srgb>,
    pub components: NEVec<Component>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Component {
    pub originating_system: Option<Text>,
    pub reference: EitherOrBoth<IfcGuid, Text>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Line {
    pub start: Point3<f64>,
    pub end: Point3<f64>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ClippingPlane {
    pub location: Point3<f64>,
    pub direction: Unit<Vector3<f64>>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Bitmap {
    pub image: Image,
    pub placement: Isometry3<f64>,
    pub height: PositiveLength,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Presentation {
    pub selected: bool,
    pub color: Option<AlphaColor<Srgb>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, strum::IntoStaticStr)]
#[strum(serialize_all = "lowercase")]
pub enum ImageFormat {
    Png,
    Jpg,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Image {
    pub mut(self) format: ImageFormat,
    pub mut(self) content: Box<[u8]>,
}

impl TryFrom<Box<[u8]>> for Image {
    type Error = Box<[u8]>;

    fn try_from(value: Box<[u8]>) -> Result<Self, Self::Error> {
        match imagesize::image_type(&value) {
            Ok(ImageType::Png) => Ok(Self { format: ImageFormat::Png, content: value }),
            Ok(ImageType::Jpeg) => Ok(Self { format: ImageFormat::Jpg, content: value }),
            Ok(_) | Err(ImageError::NotSupported | ImageError::CorruptedImage | ImageError::IoError(_)) => Err(value),
        }
    }
}

impl Codec for Image {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> {
        let text = reader.text(node);
        Validated::from(
            reader
                .file(text.trim())
                .and_then(|content| Self::try_from(content).map_err(|_: Box<[u8]>| reader.local_name(node).map_or_else(convert::identity, |element| reader.refused(element, Some(text.trim()))))),
        )
    }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> {
        let Self { format, content } = self;
        let held = Sha256::digest(content);
        let name = format!("{}.{}", HEXLOWER.encode_display(held.as_ref()), <&str>::from(format));
        writer.xot.append_text(node, &name).map_err(writer.xml())?;
        writer.file(&name, content, Some(held), CompressionMethod::Stored)
    }

    fn occurrence(reader: &Reader<'_>, node: Node) -> Option<Validated<Self, BcfError>> { holds_text(reader.xot, node).then(|| Self::read(reader, node)) }
}

codec! {
    Visualization {
        element components(&[], COMPONENTS) = default,
        inline camera,
        element lines(&["Lines"], "Line"),
        element clipping_planes(&["ClippingPlanes"], "ClippingPlane"),
        element bitmaps(&["Bitmaps"], "Bitmap"),
    }
    Components {
        element selection(&["Selection"], COMPONENT),
        element visibility(&[], "Visibility"),
        element coloring(&["Coloring"], "Color"),
    }
    Visibility {
        attribute default(&[], "DefaultVisibility") = default,
        element view_setup_hints(&[], "ViewSetupHints") = default,
        element exceptions(&["Exceptions"], COMPONENT),
    }
    Coloring {
        attribute color(&[], "Color"),
        element components(&[COMPONENTS], COMPONENT),
    }
    Component {
        element originating_system(&[], "OriginatingSystem"),
        inline reference,
    }
    Line {
        element start(&[], "StartPoint"),
        element end(&[], "EndPoint"),
    }
    ClippingPlane {
        element location(&[], "Location"),
        element direction(&[], "Direction"),
    }
}

impl Simple for StrictlyPositiveFinite {
    fn decode(text: &str) -> Result<Self, BcfError> {
        let ratio = f64::decode(text)?;
        Self::new(ratio).map_err(|source| BcfError::AspectRatio { ratio, source })
    }

    fn encode(&self) -> Cow<'_, str> { Cow::Owned(self.get().to_string()) }
}

impl Simple for FieldOfView {
    fn decode(text: &str) -> Result<Self, BcfError> { f64::decode(text).and_then(|angle| Self::try_new(Angle::new::<degree>(angle))) }

    fn encode(&self) -> Cow<'_, str> { Cow::Owned(self.into_inner().get::<degree>().to_string()) }
}

impl Simple for PositiveLength {
    fn decode(text: &str) -> Result<Self, BcfError> {
        f64::decode(text).and_then(|length| Self::try_new(Length::new::<meter>(length)).map_err(|PositiveLengthError::PredicateViolated| BcfError::Constrained(Constraint::Length(length))))
    }

    fn encode(&self) -> Cow<'_, str> { Cow::Owned(self.get::<meter>().to_string()) }
}

impl Simple for AlphaColor<Srgb> {
    fn decode(text: &str) -> Result<Self, BcfError> {
        let encoding = &HEXUPPER_PERMISSIVE;
        let error = |source| BcfError::Encoded { alphabet: Alphabet::Hex, text: text.into(), source };
        let length = encoding.decode_len(text.len()).map_err(error)?;
        let mut channels = [0; 4];
        let bytes = match channels.get_mut(..length) {
            Some(output) => {
                let written = encoding.decode_mut(text.as_bytes(), output).map_err(|partial| error(partial.error))?;
                Cow::Borrowed(&output[..written])
            }
            None => Cow::Owned(encoding.decode(text.as_bytes()).map_err(error)?),
        };
        match bytes[..] {
            [r, g, b] => Ok(Self::from_rgb8(r, g, b)),
            [alpha, r, g, b] => Ok(Self::from_rgba8(r, g, b, alpha)),
            _ => Err(BcfError::Constrained(Constraint::Color(bytes.len()))),
        }
    }

    fn encode(&self) -> Cow<'_, str> {
        let Rgba8 { r, g, b, a: alpha } = self.to_rgba8();
        Cow::Owned(match alpha {
            u8::MAX => HEXUPPER.encode(&[r, g, b]),
            _ => HEXUPPER.encode(&[alpha, r, g, b]),
        })
    }
}

impl Codec for Camera {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> {
        let projected = |camera: Node, projection: Validated<Projection, BcfError>| {
            let ratio = match reader.upgrade {
                Some(_) => reader.element::<Option<StrictlyPositiveFinite>>(camera, &[], ASPECT_RATIO).map(|ratio| ratio.unwrap_or(typed_floats::as_const!(StrictlyPositiveFinite, 1.0))),
                None => reader.element(camera, &[], ASPECT_RATIO),
            };
            placement(reader, camera, CAMERA).map3(projection, ratio, |placement, projection, aspect_ratio| Self { placement, projection, aspect_ratio })
        };
        match named(reader.xot, node, ORTHOGONAL_CAMERA).map(Either::Left).chain(named(reader.xot, node, PERSPECTIVE_CAMERA).map(Either::Right)).exactly_one() {
            Ok(Either::Left(camera)) => projected(camera, reader.element(camera, &[], VIEW_TO_WORLD_SCALE).map(Projection::Orthogonal)),
            Ok(Either::Right(camera)) => projected(camera, reader.element(camera, &[], FIELD_OF_VIEW).map(Projection::Perspective)),
            Err(_) => Validated::fail(reader.refused(ORTHOGONAL_CAMERA, None)),
        }
    }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> {
        let Self { placement, projection, aspect_ratio } = self;
        let (camera, field, value) = match projection {
            Projection::Orthogonal(scale) => (ORTHOGONAL_CAMERA, VIEW_TO_WORLD_SCALE, scale.encode()),
            Projection::Perspective(angle) => (PERSPECTIVE_CAMERA, FIELD_OF_VIEW, angle.encode()),
        };
        let camera = writer.append(node, camera)?;
        place(writer, camera, CAMERA, placement)?;
        writer.text(camera, field, &value)?;
        writer.element(camera, &[], ASPECT_RATIO, aspect_ratio)
    }
}

impl Codec for BTreeSet<ViewSetupHint> {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> {
        ViewSetupHint::VARIANTS
            .iter()
            .map(|&hint| reader.attribute::<Option<bool>>(node, &[], hint.into()).map(|shown| shown.unwrap_or_default().then_some(hint)))
            .collect::<Validated<Vec<_>, _>>()
            .map(|hints| hints.into_iter().flatten().collect())
    }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> { self.iter().try_for_each(|&hint| writer.attribute(node, &[], hint.into(), &true)) }
}

impl Codec for EitherOrBoth<IfcGuid, Text> {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> { sides(reader, reader.attribute(node, &[], IFC_GUID), reader.element(node, &[], AUTHORING_TOOL_ID), IFC_GUID) }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> {
        self.as_ref().right().into_iter().try_for_each(|tool| writer.element(node, &[], AUTHORING_TOOL_ID, tool))?;
        self.as_ref().left().into_iter().try_for_each(|identity| writer.attribute(node, &[], IFC_GUID, identity))
    }
}

impl Codec for Bitmap {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> {
        reader.element(node, &[], REFERENCE).map3(placement(reader, node, BITMAP), reader.element(node, &[], HEIGHT), |image, placement, height| Self { image, placement, height })
    }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> {
        let Self { image, placement, height } = self;
        writer.text(node, "Format", image.format.into())?;
        writer.element(node, &[], REFERENCE, image)?;
        place(writer, node, BITMAP, placement)?;
        writer.element(node, &[], HEIGHT, height)
    }
}

impl Codec for Vector3<f64> {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> {
        let [x, y, z] = AXES.map(|axis| reader.element(node, &[], axis));
        x.map3(y, z, Self::new)
    }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> { iter::zip(AXES, self.iter()).try_for_each(|(axis, value)| writer.element(node, &[], axis, value)) }
}

impl Codec for Unit<Vector3<f64>> {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> {
        Vector3::read(reader, node)
            .and_then(|vector| unit(vector).map_or_else(|| Validated::fail(reader.local_name(node).map_or_else(convert::identity, |element| reader.refused(element, None))), Validated::Good))
    }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> { self.as_ref().write(writer, node) }
}

impl Codec for Point3<f64> {
    fn read(reader: &Reader<'_>, node: Node) -> Validated<Self, BcfError> { Vector3::read(reader, node).map(Self::from) }

    fn write(&self, writer: &mut Writer<'_>, node: Node) -> Result<(), BcfError> { self.coords.write(writer, node) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VISIBILITY]

impl Components {
    pub fn presentation(&self) -> impl Fn(Option<&EitherOrBoth<IfcGuid, Text>>, Option<ViewSetupHint>) -> Option<Presentation> {
        fn identities(reference: &EitherOrBoth<IfcGuid, Text>) -> impl Iterator<Item = Either<IfcGuid, &Text>> {
            let (identity, tool) = reference.as_ref().left_and_right();
            iter::chain(identity.copied().map(Either::Left), tool.map(Either::Right))
        }

        #[derive(Default)]
        struct Style {
            selected: bool,
            exception: bool,
            color: Option<(usize, AlphaColor<Srgb>)>,
        }

        let Self { selection, visibility, coloring } = self;
        let mut indexed = HashMap::<_, Style>::new();
        selection.iter().flat_map(|component| identities(&component.reference)).for_each(|identity| indexed.entry(identity).or_default().selected = true);
        visibility
            .iter()
            .flat_map(|visibility| &visibility.exceptions)
            .flat_map(|component| identities(&component.reference))
            .for_each(|identity| indexed.entry(identity).or_default().exception = true);
        coloring
            .iter()
            .enumerate()
            .flat_map(|(order, colored)| colored.components.iter().flat_map(|component| identities(&component.reference)).map(move |identity| (identity, (order, colored.color))))
            .for_each(|(identity, color)| {
                indexed.entry(identity).or_default().color.get_or_insert(color);
            });
        move |reference, hint| {
            let matched = reference.into_iter().flat_map(identities).filter_map(|identity| indexed.get(&identity));
            let Style { selected, exception, color } = matched.fold(Style::default(), |held, found| Style {
                selected: held.selected || found.selected,
                exception: held.exception || found.exception,
                color: iter::chain(held.color, found.color).min_by_key(|(order, _)| *order),
            });
            visibility.as_ref().is_none_or(|stated| stated.shows(hint) != exception).then_some(Presentation { selected, color: color.map(|(_, color)| color) })
        }
    }
}

impl Visibility {
    #[must_use]
    pub fn from_components(default: bool, visible: impl IntoIterator<Item = (Component, Option<ViewSetupHint>)>, hidden: impl IntoIterator<Item = (Component, Option<ViewSetupHint>)>) -> Self {
        let (view_setup_hints, mut exceptions): (BTreeSet<_>, Vec<_>) = visible
            .into_iter()
            .filter_map(|(component, hint)| match hint {
                _ if !default => Some(Either::Right(component)),
                hint => hint.map(Either::Left),
            })
            .partition_map(convert::identity);
        let stated = Self { default, view_setup_hints, exceptions: Vec::new() };
        exceptions.extend(hidden.into_iter().filter_map(|(component, hint)| stated.shows(hint).then_some(component)));
        Self { exceptions, ..stated }
    }

    fn shows(&self, hint: Option<ViewSetupHint>) -> bool { hint.map_or(self.default, |category| self.view_setup_hints.contains(&category)) }
}

// --- [PLACEMENT]

fn unit(vector: Vector3<f64>) -> Option<Unit<Vector3<f64>>> { Unit::try_new(vector / vector.amax().max(f64::MIN_POSITIVE), 0.0) }

fn placement(reader: &Reader<'_>, node: Node, [location, direction, up]: [&'static str; 3]) -> Validated<Isometry3<f64>, BcfError> {
    reader
        .element::<Point3<f64>>(node, &[], location)
        .map3(reader.element::<Vector3<f64>>(node, &[], direction), reader.element::<Vector3<f64>>(node, &[], up), |origin, toward, upward| (origin, toward, upward))
        .and_then(|(origin, toward, upward)| {
            unit(toward)
                .zip(unit(upward))
                .and_then(|(forward, upward)| {
                    Unit::try_new(upward.cross(&forward), 0.0).map(|right| {
                        let rotation = UnitQuaternion::from_basis_unchecked(&[*right, forward.cross(&right), *forward]);
                        Isometry3::from_parts(Translation3::from(origin.coords), rotation)
                    })
                })
                .map_or_else(|| Validated::fail(reader.refused(up, None)), Validated::Good)
        })
}

fn place(writer: &mut Writer<'_>, node: Node, [location, direction, up]: [&'static str; 3], placement: &Isometry3<f64>) -> Result<(), BcfError> {
    writer.element(node, &[], location, &Point3::from(placement.translation.vector))?;
    writer.element(node, &[], direction, &placement.rotation.transform_vector(&Vector3::z()))?;
    writer.element(node, &[], up, &placement.rotation.transform_vector(&Vector3::y()))
}
