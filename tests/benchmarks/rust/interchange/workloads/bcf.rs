use std::io::{Cursor, Write as _};

use indexmap::IndexMap;
use nalgebra::Vector3;
use rasm_bcf::{IfcGuid, Issues, Projection, Topic, TopicUuid, Uuid, ViewpointUuid, read};
use rasm_bench::{Xxh3, assert_digest, must};
use uom::si::angle::degree;
use uom::si::length::meter;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

use super::{Prepared, Regime, must_many, prepared};

// --- [CONSTANTS] -----------------------------------------------------------------------

const TITLE: &str = "Façade & structure 東京";
const VIEWPOINTS: u32 = 2;

// --- [OPERATIONS] ----------------------------------------------------------------------

fn topic_id(index: u32) -> Uuid { Uuid::from_u128(u128::from(index) + 1) }

fn viewpoint_id(index: u32, view: u32) -> Uuid { Uuid::from_u128(0x1000 + u128::from(index * VIEWPOINTS + view)) }

fn component_id(index: u32, view: u32) -> Uuid { Uuid::from_u128(0x2000 + u128::from(index * VIEWPOINTS + view)) }

fn view_count(regime: Regime) -> u32 {
    match regime {
        Regime::Compact => 1,
        Regime::Complex => VIEWPOINTS,
    }
}

fn fixture(count: u32, regime: Regime) -> Vec<u8> {
    let mut writer = ZipWriter::new(Cursor::new(Vec::new()));
    let mut entry = |name: &str, xml: &str| {
        must(writer.start_file(name, SimpleFileOptions::DEFAULT.compression_method(CompressionMethod::Deflated)));
        must(writer.write_all(xml.as_bytes()));
    };
    entry("bcf.version", r#"<?xml version="1.0" encoding="UTF-8"?><Version VersionId="3.0"/>"#);
    for index in 0..count {
        let topic = topic_id(index);
        let references = (0..view_count(regime))
            .map(|view| {
                let id = viewpoint_id(index, view);
                format!(r#"<ViewPoint Guid="{id}"><Viewpoint>{id}.bcfv</Viewpoint><Index>{view}</Index></ViewPoint>"#)
            })
            .collect::<String>();
        entry(
            &format!("{topic}/markup.bcf"),
            &format!(
                r#"<Markup><Topic Guid="{topic}" TopicType="Clash" TopicStatus="Open">
              <Title>Façade &amp; structure 東京</Title>
              <CreationDate>2026-01-01T00:00:00Z</CreationDate>
              <CreationAuthor>coordinator@example.com</CreationAuthor>
              <Description>Inspect floor {index}</Description>
              <Viewpoints>{references}</Viewpoints></Topic></Markup>"#
            ),
        );
        for view in 0..view_count(regime) {
            let id = viewpoint_id(index, view);
            let camera = if view == 0 { "PerspectiveCamera" } else { "OrthogonalCamera" };
            let projection = if view == 0 { "<FieldOfView>60</FieldOfView>" } else { "<ViewToWorldScale>10</ViewToWorldScale>" };
            let component = IfcGuid::from(component_id(index, view));
            let clipping = match regime {
                Regime::Compact => String::new(),
                Regime::Complex => format!(
                    r#"<ClippingPlanes>
                    <ClippingPlane><Location><X>{index}</X><Y>0</Y><Z>0</Z></Location><Direction><X>2</X><Y>0</Y><Z>0</Z></Direction></ClippingPlane>
                    <ClippingPlane><Location><X>{index}</X><Y>10</Y><Z>20</Z></Location><Direction><X>0</X><Y>-3</Y><Z>0</Z></Direction></ClippingPlane>
                  </ClippingPlanes>"#
                ),
            };
            entry(
                &format!("{topic}/{id}.bcfv"),
                &format!(
                    r#"<VisualizationInfo Guid="{id}">
                  <Components><Selection><Component IfcGuid="{component}"/></Selection></Components>
                  <{camera}>
                    <CameraViewPoint><X>{index}</X><Y>{view}</Y><Z>30</Z></CameraViewPoint>
                    <CameraDirection><X>0</X><Y>0</Y><Z>1</Z></CameraDirection>
                    <CameraUpVector><X>0</X><Y>1</Y><Z>0</Z></CameraUpVector>
                    {projection}<AspectRatio>1.5</AspectRatio>
                  </{camera}>
                  {clipping}</VisualizationInfo>"#
                ),
            );
        }
    }
    must(writer.finish()).into_inner()
}

fn verify(count: u32, regime: Regime, issues: &Issues) -> u64 {
    let topics: &IndexMap<TopicUuid, Topic> = issues.as_ref();
    assert_eq!(topics.len(), must(usize::try_from(count)));
    let (mut expected, mut actual) = (Xxh3::new(), Xxh3::new());
    for index in 0..count {
        let id = topic_id(index);
        let (found, topic) = must(topics.get_key_value(&must(id.to_string().parse::<TopicUuid>())).ok_or("topic GUID"));
        expected.update(id.to_string().as_bytes());
        actual.update(found.to_string().as_bytes());
        assert_eq!(topic.title.as_str(), TITLE);
        assert_eq!(topic.viewpoints.len(), must(usize::try_from(view_count(regime))));
        for view in 0..view_count(regime) {
            let id = viewpoint_id(index, view);
            let (found, viewpoint) = must(topic.viewpoints.get_key_value(&must(id.to_string().parse::<ViewpointUuid>())).ok_or("viewpoint GUID"));
            expected.update(id.to_string().as_bytes());
            actual.update(found.to_string().as_bytes());
            let visualization = must(viewpoint.visualization.as_ref().ok_or("visualization"));
            assert_eq!(visualization.components.selection.len(), 1);
            let selected = must(visualization.components.selection.first().and_then(|component| component.reference.as_ref().left()).copied().ok_or("selected IFC GUID"));
            expected.update(component_id(index, view).as_bytes());
            actual.update(Uuid::from(selected).as_bytes());
            let camera = visualization.camera;
            assert!((camera.placement.translation.vector - Vector3::new(f64::from(index), f64::from(view), 30.0)).norm() < 1.0e-9, "camera location for {index}/{view}");
            assert!((camera.placement.rotation * Vector3::z() - Vector3::z()).norm() < 1.0e-9, "camera direction for {index}/{view}");
            assert!((camera.placement.rotation * Vector3::y() - Vector3::y()).norm() < 1.0e-9, "camera up vector for {index}/{view}");
            assert!((camera.aspect_ratio.into_inner() - 1.5).abs() < 1.0e-9, "camera aspect ratio");
            match (view, camera.projection) {
                (0, Projection::Perspective(fov)) => {
                    assert!((fov.into_inner().get::<degree>() - 60.0).abs() < 1.0e-9, "perspective field-of-view")
                }
                (1, Projection::Orthogonal(scale)) => {
                    assert!((scale.get::<meter>() - 10.0).abs() < 1.0e-9, "orthogonal scale")
                }
                _ => must(Err::<(), _>("unexpected camera projection")),
            }
            assert_eq!(
                visualization.clipping_planes.len(),
                match regime {
                    Regime::Compact => 0,
                    Regime::Complex => 2,
                }
            );
            for (plane, (location, direction)) in
                visualization.clipping_planes.iter().zip([(Vector3::new(f64::from(index), 0.0, 0.0), Vector3::x()), (Vector3::new(f64::from(index), 10.0, 20.0), -Vector3::y())])
            {
                assert!((plane.location.coords - location).norm() < 1.0e-9, "clipping plane location");
                assert!((plane.direction.as_ref() - direction).norm() < 1.0e-9, "normalized clipping plane direction");
            }
        }
    }
    let digest = actual.digest();
    must(assert_digest(expected.digest(), digest));
    digest
}

pub(super) fn parse(count: u32, regime: Regime) -> Prepared {
    let bytes = fixture(count, regime);
    prepared(move || must_many(read(Cursor::new(&bytes))), move |issues| verify(count, regime, issues))
}
