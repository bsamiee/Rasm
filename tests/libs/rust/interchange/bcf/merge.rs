use core::assert_matches;

use enum_map::enum_map;
use indexmap::{IndexMap, IndexSet};
use itertools::{Either, EitherOrBoth};
use jiff::civil;
use newtype_uuid::TypedUuid;
use rasm_bcf::issues::{Document, Extension, Project};
use rasm_bcf::markup::{Comment, Topic, Viewpoint};
use rasm_bcf::{BcfError, Guid, Issues, Text};

use crate::errors::Failure;
use crate::fixtures::{doc_with, minimal_camera, sample_issues, sample_topic, sample_viewpoint, timestamp};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn newest_picks_later_topic_and_merges_comments_viewpoints_and_relations() -> Result<(), Failure> {
    let vid1 = TypedUuid::<Viewpoint>::from_u128(0x4101);
    let vid2 = TypedUuid::<Viewpoint>::from_u128(0x4102);
    let cid_shared = TypedUuid::<Comment>::from_u128(0x4201);
    let cid_left = TypedUuid::<Comment>::from_u128(0x4202);
    let cid_right = TypedUuid::<Comment>::from_u128(0x4203);
    let related_left = TypedUuid::<Topic>::from_u128(0x91);
    let related_right = TypedUuid::<Topic>::from_u128(0x92);
    let older_remark = EitherOrBoth::Left(Text::try_new("Older comment edit")?);
    let original_comment = Comment { date: timestamp("2026-03-15T09:00:00Z")?, author: Text::try_new("a@b.c")?, remark: older_remark.clone(), modified_date: None, modified_author: None };
    let viewpoint = sample_viewpoint(minimal_camera()?)?;
    let older = Topic {
        modified_date: Some(timestamp("2026-03-15T10:00:00Z")?),
        viewpoints: IndexMap::from([(vid1, viewpoint.clone())]),
        related_topics: IndexSet::from([related_left]),
        comments: IndexMap::from([
            (cid_shared, Comment { modified_date: Some(timestamp("2026-03-15T11:00:00Z")?), ..original_comment.clone() }),
            (cid_left, Comment { remark: EitherOrBoth::Left(Text::try_new("Left only")?), ..original_comment.clone() }),
        ]),
        ..sample_topic("Older title")?
    };
    let newer = Topic {
        modified_date: Some(timestamp("2026-03-16T10:00:00Z")?),
        viewpoints: IndexMap::from([(vid2, viewpoint)]),
        related_topics: IndexSet::from([related_right]),
        comments: IndexMap::from([
            (cid_shared, Comment { remark: EitherOrBoth::Left(Text::try_new("Earlier comment edit")?), modified_date: Some(timestamp("2026-03-15T10:00:00Z")?), ..original_comment }),
            (cid_right, Comment {
                date: timestamp("2026-03-16T09:00:00Z")?,
                author: Text::try_new("b@b.c")?,
                remark: EitherOrBoth::Left(Text::try_new("Right only")?),
                modified_date: None,
                modified_author: None,
            }),
        ]),
        ..sample_topic("Newer title")?
    };
    let merged = Topic::merge_latest(older, newer);
    assert_eq!(merged.title.as_str(), "Newer title");
    assert_eq!(merged.viewpoints.keys().copied().collect::<IndexSet<_>>(), IndexSet::from([vid1, vid2]));
    assert_eq!(merged.related_topics, IndexSet::from([related_left, related_right]));
    assert_eq!(merged.comments.keys().copied().collect::<IndexSet<_>>(), IndexSet::from([cid_shared, cid_left, cid_right]));
    assert_eq!(merged.comments[&cid_shared].remark, older_remark);
    Ok(())
}

#[test]
fn newest_handles_civil_and_missing_modified_dates() -> Result<(), Failure> {
    let left = sample_topic("Left")?;
    let right = Topic { modified_date: Some(Either::Right(civil::date(2026, 3, 20).at(12, 0, 0, 0))), ..sample_topic("Right")? };
    assert_eq!(Topic::merge_latest(left.clone(), right.clone()).title.as_str(), "Right");
    let left = Topic { modified_date: Some(Either::Right(civil::date(2026, 3, 21).at(12, 0, 0, 0))), ..left };
    assert_eq!(Topic::merge_latest(left, right).title.as_str(), "Left");
    Ok(())
}

#[test]
fn merge_preserves_topic_order_and_unions_documents_and_extensions() -> Result<(), Failure> {
    let tid1 = TypedUuid::<Topic>::from_u128(0x5101);
    let tid2 = TypedUuid::<Topic>::from_u128(0x5102);
    let did1 = TypedUuid::<Document>::from_u128(0x5201);
    let did2 = TypedUuid::<Document>::from_u128(0x5202);
    let stage = |name| -> Result<_, BcfError> { Ok(enum_map! { Extension::Stage => IndexSet::from([Text::try_new(name)?]), _ => IndexSet::new() }) };
    let documents = [(did1, doc_with("a.pdf", b"a")?), (did2, doc_with("b.pdf", b"b")?)];
    let [left_document, right_document] = documents.clone();
    let left = Issues::new(None, stage("SD")?, IndexMap::from([left_document]), IndexMap::from([(tid1, sample_topic("One")?)]))?;
    let right = Issues::new(
        Some(Project { id: Text::try_new("P2")?, name: None }),
        stage("CD")?,
        IndexMap::from([right_document]),
        IndexMap::from([(tid1, sample_topic("One updated")?), (tid2, sample_topic("Two")?)]),
    )?;
    let merged = left.merge(right, |_, incoming| incoming)?;
    assert_eq!(merged.project.as_ref().map(|project| project.id.as_str()), Some("P2"));
    assert_eq!(merged.documents, IndexMap::from(documents));
    assert_eq!(merged.extensions[Extension::Stage], IndexSet::from([Text::try_new("SD")?, Text::try_new("CD")?]));
    assert_eq!(merged.topics.keys().copied().collect::<Vec<_>>(), [tid1, tid2]);
    assert_eq!(merged.topics[&tid1].title.as_str(), "One updated");
    Ok(())
}

#[test]
fn merge_refuses_dangling_viewpoint_introduced_by_topic_combiner() -> Result<(), Failure> {
    let tid = TypedUuid::<Topic>::from_u128(0x5301);
    let vid = TypedUuid::<Viewpoint>::from_u128(0x5302);
    let cid = TypedUuid::<Comment>::from_u128(0x5303);
    let left_topic = Topic {
        viewpoints: IndexMap::from([(vid, sample_viewpoint(minimal_camera()?)?)]),
        comments: IndexMap::from([(cid, Comment {
            date: timestamp("2026-03-15T10:00:00Z")?,
            author: Text::try_new("a@b.c")?,
            remark: EitherOrBoth::Right(vid),
            modified_date: None,
            modified_author: None,
        })]),
        ..sample_topic("Left")?
    };
    let left = sample_issues(tid, left_topic)?;
    let right = sample_issues(tid, sample_topic("Right")?)?;
    let got = left.merge(right, |held, _| Topic { viewpoints: IndexMap::new(), ..held });
    assert_matches!(got, Err(errors) if matches!(errors.first(), BcfError::Dangling { topic, guid } if *topic == tid && *guid == Guid::Viewpoint(vid)));
    Ok(())
}
