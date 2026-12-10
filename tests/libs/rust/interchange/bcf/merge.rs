use std::assert_matches;

use enum_map::EnumMap;
use indexmap::{IndexMap, IndexSet};
use itertools::{Either, EitherOrBoth};
use jiff::civil;
use newtype_uuid::GenericUuid as _;
use rasm_bcf::{BcfError, Comment, CommentUuid, Document, Extension, Guid, Issues, Project, Text, Topic, Uuid, merge, newest};

use crate::{Failure, doc_uuid, doc_with, minimal_camera, sample_issues, sample_topic, sample_viewpoint, text, timestamp, topic_uuid, viewpoint_uuid};

// --- [OPERATIONS] ----------------------------------------------------------------------

#[test]
fn newest_picks_later_topic_and_merges_comments_viewpoints_and_relations() -> Result<(), Failure> {
    let vid1 = viewpoint_uuid(0x4101);
    let vid2 = viewpoint_uuid(0x4102);
    let cid_shared = CommentUuid::from_untyped_uuid(Uuid::from_u128(0x4201));
    let cid_left = CommentUuid::from_untyped_uuid(Uuid::from_u128(0x4202));
    let cid_right = CommentUuid::from_untyped_uuid(Uuid::from_u128(0x4203));
    let mut older = sample_topic("Older title")?;
    older.modified_date = Some(timestamp("2026-03-15T10:00:00Z")?);
    older.viewpoints.insert(vid1, sample_viewpoint(minimal_camera()?)?);
    older.related_topics.insert(topic_uuid(0x91));
    older.comments.insert(
        cid_shared,
        Comment {
            date: timestamp("2026-03-15T09:00:00Z")?,
            author: text("a@b.c")?,
            remark: EitherOrBoth::Left(text("Older comment edit")?),
            modified_date: Some(timestamp("2026-03-15T11:00:00Z")?),
            modified_author: None,
        },
    );
    older
        .comments
        .insert(cid_left, Comment { date: timestamp("2026-03-15T09:00:00Z")?, author: text("a@b.c")?, remark: EitherOrBoth::Left(text("Left only")?), modified_date: None, modified_author: None });
    let mut newer = sample_topic("Newer title")?;
    newer.modified_date = Some(timestamp("2026-03-16T10:00:00Z")?);
    newer.viewpoints.insert(vid2, sample_viewpoint(minimal_camera()?)?);
    newer.related_topics.insert(topic_uuid(0x92));
    newer.comments.insert(
        cid_shared,
        Comment {
            date: timestamp("2026-03-15T09:00:00Z")?,
            author: text("a@b.c")?,
            remark: EitherOrBoth::Left(text("Earlier comment edit")?),
            modified_date: Some(timestamp("2026-03-15T10:00:00Z")?),
            modified_author: None,
        },
    );
    newer
        .comments
        .insert(cid_right, Comment { date: timestamp("2026-03-16T09:00:00Z")?, author: text("b@b.c")?, remark: EitherOrBoth::Left(text("Right only")?), modified_date: None, modified_author: None });
    let merged = newest(older, newer);
    assert_eq!(merged.title.as_str(), "Newer title");
    assert_eq!(merged.viewpoints.keys().copied().collect::<IndexSet<_>>(), IndexSet::from([vid1, vid2]));
    assert_eq!(merged.related_topics, IndexSet::from([topic_uuid(0x91), topic_uuid(0x92)]));
    assert_eq!(merged.comments.keys().copied().collect::<IndexSet<_>>(), IndexSet::from([cid_shared, cid_left, cid_right]));
    assert_eq!(merged.comments[&cid_shared].remark, EitherOrBoth::Left(text("Older comment edit")?));
    Ok(())
}

#[test]
fn newest_handles_civil_and_missing_modified_dates() -> Result<(), Failure> {
    let mut left = sample_topic("Left")?;
    let mut right = sample_topic("Right")?;
    right.modified_date = Some(Either::Right(civil::date(2026, 3, 20).at(12, 0, 0, 0)));
    assert_eq!(newest(left.clone(), right.clone()).title.as_str(), "Right");
    left.modified_date = Some(Either::Right(civil::date(2026, 3, 21).at(12, 0, 0, 0)));
    assert_eq!(newest(left, right).title.as_str(), "Left");
    Ok(())
}

#[test]
fn merge_preserves_topic_order_and_unions_documents_and_extensions() -> Result<(), Failure> {
    let tid1 = topic_uuid(0x5101);
    let tid2 = topic_uuid(0x5102);
    let did1 = doc_uuid(0x5201);
    let did2 = doc_uuid(0x5202);
    let mut ext1 = EnumMap::<Extension, IndexSet<Text>>::default();
    ext1[Extension::Stage].insert(text("SD")?);
    let mut ext2 = EnumMap::<Extension, IndexSet<Text>>::default();
    ext2[Extension::Stage].insert(text("CD")?);
    let left = Issues::new(None, ext1, IndexMap::from([(did1, doc_with("a.pdf", b"a")?)]), IndexMap::from([(tid1, sample_topic("One")?)]))?;
    let right = Issues::new(
        Some(Project { id: text("P2")?, name: None }),
        ext2,
        IndexMap::from([(did2, doc_with("b.pdf", b"b")?)]),
        IndexMap::from([(tid1, sample_topic("One updated")?), (tid2, sample_topic("Two")?)]),
    )?;
    let merged = merge(left, right, |_, incoming| incoming)?;
    assert_eq!(AsRef::<Option<Project>>::as_ref(&merged).as_ref().map(|project| project.id.as_str()), Some("P2"));
    assert_eq!(AsRef::<IndexMap<_, Document>>::as_ref(&merged), &IndexMap::from([(did1, doc_with("a.pdf", b"a")?), (did2, doc_with("b.pdf", b"b")?)]));
    assert_eq!(AsRef::<EnumMap<Extension, IndexSet<Text>>>::as_ref(&merged)[Extension::Stage], IndexSet::from([text("SD")?, text("CD")?]));
    let keys: Vec<_> = AsRef::<IndexMap<_, Topic>>::as_ref(&merged).keys().copied().collect();
    assert_eq!(keys, vec![tid1, tid2]);
    assert_eq!(AsRef::<IndexMap<_, Topic>>::as_ref(&merged)[&tid1].title.as_str(), "One updated");
    Ok(())
}

#[test]
fn merge_refuses_dangling_viewpoint_introduced_by_topic_combiner() -> Result<(), Failure> {
    let tid = topic_uuid(0x5301);
    let vid = viewpoint_uuid(0x5302);
    let cid = CommentUuid::from_untyped_uuid(Uuid::from_u128(0x5303));
    let mut left_topic = sample_topic("Left")?;
    left_topic.viewpoints.insert(vid, sample_viewpoint(minimal_camera()?)?);
    left_topic.comments.insert(cid, Comment { date: timestamp("2026-03-15T10:00:00Z")?, author: text("a@b.c")?, remark: EitherOrBoth::Right(vid), modified_date: None, modified_author: None });
    let left = sample_issues(tid, left_topic)?;
    let right = sample_issues(tid, sample_topic("Right")?)?;
    let got = merge(left, right, |held, _| Topic { viewpoints: IndexMap::new(), ..held });
    assert_matches!(got, Err(errors) if matches!(errors.first(), BcfError::Dangling { topic, guid } if *topic == tid && *guid == Guid::Viewpoint(vid)));
    Ok(())
}
