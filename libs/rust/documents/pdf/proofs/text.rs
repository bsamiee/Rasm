use core::ops::Range;
use core::{iter, ptr};
use std::borrow::Cow;

use kurbo::Point;
use similar::{Algorithm, DiffTag, capture_diff_slices};
use unicode_segmentation::UnicodeSegmentation as _;

use crate::extraction::text::{Matching, Text};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default)]
pub struct Options {
    pub algorithm: Algorithm,
    pub matching: Matching,
    pub preserve_breaks: bool,
}

#[derive(Debug, Clone)]
pub struct Change<'text> {
    pub tag: DiffTag,
    pub before: Vec<Passage<'text>>,
    pub after: Vec<Passage<'text>>,
}

#[derive(Debug, Clone)]
pub struct Passage<'text> {
    pub page: &'text Text,
    pub bytes: Range<usize>,
}

impl<'text> Passage<'text> {
    #[must_use]
    pub fn text(&self) -> Option<&'text str> { self.page.as_ref().get(self.bytes.clone()) }

    pub fn regions(&self) -> impl Iterator<Item = [Point; 4]> { self.page.regions(self.bytes.clone()) }
}

#[derive(Debug, PartialEq, Eq, Hash)]
enum Key<'text> {
    Text(Cow<'text, str>),
    LineBreak,
    PageBreak,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

pub fn differences(pages: [&[Text]; 2], options: Options) -> impl Iterator<Item = Change<'_>> {
    selected(pages, options, |_, _| true)
}

pub(super) fn selected<'text>(
    pages: [&'text [Text]; 2],
    options: Options,
    includes: impl Fn(usize, &Passage<'text>) -> bool,
) -> impl Iterator<Item = Change<'text>> {
    let [(old, old_keys), (new, new_keys)] = [0_usize, 1].map(|side| {
        tokens(pages[side], options).enumerate()
            .filter_map(|(index, (passage, key))| includes(side, &passage).then_some(((index, passage), key)))
            .unzip::<_, _, Vec<_>, Vec<_>>()
    });
    capture_diff_slices(options.algorithm, &old_keys, &new_keys).into_iter().filter_map(move |operation| match operation.as_tag_tuple() {
        (DiffTag::Equal, ..) => None,
        (tag, removed, added) => Some(Change { tag, before: located(pages[0], &old, removed), after: located(pages[1], &new, added) }),
    })
}

fn tokens(pages: &[Text], options: Options) -> impl Iterator<Item = (Passage<'_>, Key<'_>)> {
    pages.iter().enumerate().flat_map(move |(index, page)| {
        let boundary = (options.preserve_breaks && index > 0).then_some((Passage { page, bytes: 0..0 }, Key::PageBreak));
        let words = page.as_ref().split_word_bound_indices().filter_map(move |(start, word)| {
            let key = match word {
                space if space.chars().all(char::is_whitespace) => (options.preserve_breaks && space.contains(['\r', '\n', '\u{2028}', '\u{2029}'])).then_some(Key::LineBreak),
                text => {
                    let key = options.matching.key(text);
                    (!key.is_empty()).then_some(Key::Text(key))
                }
            }?;
            Some((Passage { page, bytes: start..start + word.len() }, key))
        });
        iter::chain(boundary, words)
    })
}

fn located<'text>(pages: &'text [Text], positions: &[(usize, Passage<'text>)], range: Range<usize>) -> Vec<Passage<'text>> {
    match &positions[range.clone()] {
        [] => match (positions.get(range.start), pages.last()) {
            (Some((_, next)), _) => vec![Passage { page: next.page, bytes: next.bytes.start..next.bytes.start }],
            (None, Some(page)) => {
                let end = page.as_ref().len();
                vec![Passage { page, bytes: end..end }]
            }
            (None, None) => Vec::new(),
        },
        selected => selected
            .chunk_by(|(left, first), (right, second)| left + 1 == *right && ptr::eq(first.page, second.page))
            .filter_map(|group| {
                let (_, first) = group.first()?;
                let (_, last) = group.last()?;
                Some(Passage { page: first.page, bytes: first.bytes.start..last.bytes.end })
            })
            .collect(),
    }
}
