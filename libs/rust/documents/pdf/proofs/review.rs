use core::hash::{BuildHasher as _, Hash};
use core::num::NonZero;
use core::ops::Range;
use core::{iter, ptr, slice};
use std::collections::{BTreeMap, BTreeSet, HashMap};

use derive_where::derive_where;
use fast_image_resize::{FilterType, ResizeAlg, ResizeOptions, Resizer};
use image::RgbaImage;
use itertools::Itertools as _;
use kurbo::{Rect, Size};
use nonempty_collections::NEVec;
use pdf_oxide::document::ReadingOrder;
use pixel_diff::DiffOptions;
use similar::{Algorithm, DiffTag, capture_diff_slices_by_key};
use strict_num::NormalizedF64;
use unicode_segmentation::UnicodeSegmentation as _;
use xxhash_rust::xxh3::{Xxh3Default, Xxh3DefaultBuilder, xxh3_64};

use super::overlay::{Overlay, Registration, overlay};
use super::{Appearance, Comparison, Difference, Raster, Renderer, comparison, text};
use crate::extraction::text::{Matching, Text, pages};
use crate::placement::{Placement, area};
use crate::prepress::{Intent, Sheet, impose};
use crate::{Document, PdfError, Subject, frame};

// --- [TYPES] ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
pub struct Alignment {
    pub reading_order: ReadingOrder,
    pub matching: Matching,
    pub thumbnail_edge: NonZero<u16>,
    pub grid_edge: NonZero<u8>,
    pub text_fraction: NormalizedF64,
    pub size_weight: NormalizedF64,
    pub scan_size_weight: NormalizedF64,
    pub minimum_similarity: NormalizedF64,
}

impl Default for Alignment {
    fn default() -> Self {
        Self {
            reading_order: ReadingOrder::ColumnAware,
            matching: Matching { ignore_case: true, ignore_diacritics: true },
            thumbnail_edge: const { NonZero::new(96).unwrap() },
            grid_edge: const { NonZero::new(8).unwrap() },
            text_fraction: NormalizedF64::new_clamped(0.75),
            size_weight: NormalizedF64::new_clamped(0.04),
            scan_size_weight: NormalizedF64::new_clamped(0.05),
            minimum_similarity: NormalizedF64::new_clamped(0.5),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum PageMatch {
    Paired(Registration),
    Deleted(usize),
    Inserted(usize),
}

#[derive_where(Debug)]
pub struct Review<'document> {
    documents: [&'document Document; 2],
    pages: Vec<PageMatch>,
    #[derive_where(skip(Debug))]
    text: [Vec<Text>; 2],
    text_failures: [Vec<(Subject, PdfError)>; 2],
    ignored: BTreeMap<[usize; 2], Vec<Rect>>,
}

impl<'document> Review<'document> {
    pub fn new(documents: [&'document Document; 2], anchors: &[Comparison<'_>], alignment: Alignment, raster: &Raster) -> Result<Self, PdfError> {
        let page_counts = documents.map(Document::page_count);
        anchors.iter().try_fold(None::<[usize; 2]>, |prior, anchor| {
            let pair = anchor.registration;
            prior.is_none_or(|[before, after]| pair.pages[0] > before && pair.pages[1] > after).ok_or(PdfError::AnchorOrder { pages: pair.pages })?;
            let placed = pair.pages(documents)?;
            area(pair.window(placed.map(|(_, _, bounds)| bounds))?)?;
            Ok::<_, PdfError>(Some(pair.pages))
        })?;
        let [(before, before_failures), (after, after_failures)] = [0_usize, 1].map(|side| match pages(documents[side], 0..page_counts[side], alignment.reading_order) {
            Ok(pages) => pages.map(|page| page.map_err(Into::into)).partition_result::<Vec<_>, Vec<_>, _, _>(),
            Err(error) => (Vec::new(), vec![(Subject::Part(side), error)]),
        });
        let text = [before, after];
        let raster = Raster { appearance: Appearance::default(), ..raster.clone() };
        let mut renderers = documents.try_map(|document| Renderer::new(document, &raster))?;
        let mut correspondence = Vec::with_capacity(page_counts[0].max(page_counts[1]));
        let identical = ptr::eq(documents[0].as_ref(), documents[1].as_ref());
        gaps(page_counts.map(|end| 0..end), anchors.iter().map(|anchor| anchor.registration)).try_for_each(|(span, anchor)| {
            let paired = match span.clone() {
                [old, new] if old.is_empty() || new.is_empty() => Vec::new(),
                [old, new] if identical && old == new => old.map(|index| [index; 2]).collect(),
                [old, new] => {
                    let [first, second] = &mut renderers;
                    let profiles = [(first, &text[0], old), (second, &text[1], new)].try_map(|(renderer, content, range)| signatures(renderer, content, range, &alignment))?;
                    align(profiles.each_ref().map(Vec::as_slice), &alignment)
                }
            };
            let matches = paired.into_iter().map(|pages| Registration { pages, .. });
            correspondence
                .extend(gaps(span, matches).flat_map(|([deleted, inserted], pair)| deleted.map(PageMatch::Deleted).chain(inserted.map(PageMatch::Inserted)).chain(pair.map(PageMatch::Paired))));
            correspondence.extend(anchor.map(PageMatch::Paired));
            Ok::<_, PdfError>(())
        })?;

        let ignored = anchors.iter().filter(|anchor| !anchor.ignored.is_empty()).map(|anchor| (anchor.registration.pages, anchor.ignored.to_vec())).collect();
        Ok(Self { documents, pages: correspondence, text, text_failures: [before_failures, after_failures], ignored })
    }

    #[must_use]
    pub fn pages(&self) -> &[PageMatch] { &self.pages }

    fn comparison(&self, registration: Registration) -> Comparison<'_> { Comparison { registration, ignored: self.ignored.get(&registration.pages).map_or(&[], Vec::as_slice) } }

    // --- [TEXT_CHANGES]

    pub fn text(&self, options: text::Options) -> impl Iterator<Item = (usize, text::Change<'_>)> {
        let mut content = self.text.each_ref().map(|pages| pages.iter().peekable());
        let mut select = move |side: usize, page| match page {
            Some(index) => content[side].next_if(|item| item.index == index).map(slice::from_ref),
            None => Some(&[][..]),
        };
        self.pages
            .iter()
            .copied()
            .enumerate()
            .filter_map(move |(row, entry)| {
                let (indices, scope) = match entry {
                    PageMatch::Paired(pair) => (pair.pages.map(Some), Some(self.comparison(pair))),
                    PageMatch::Deleted(page) => ([Some(page), None], None),
                    PageMatch::Inserted(page) => ([None, Some(page)], None),
                };
                let [before, after] = [0_usize, 1].map(|side| select(side, indices[side]));
                Some(text::selected([before?, after?], options, move |side, passage| scope.is_none_or(|pair| pair.includes(side, passage))).map(move |change| (row, change)))
            })
            .flatten()
    }

    #[must_use]
    pub fn text_failures(&self) -> [&[(Subject, PdfError)]; 2] { self.text_failures.each_ref().map(Vec::as_slice) }

    // --- [VISUAL_CHANGES]

    fn paired(&self) -> impl Iterator<Item = (usize, Registration)> {
        self.pages.iter().enumerate().filter_map(|(row, &entry)| match entry {
            PageMatch::Paired(registration) => Some((row, registration)),
            PageMatch::Deleted(_) | PageMatch::Inserted(_) => None,
        })
    }

    pub fn visual<'review, 'options>(
        &'review self,
        raster: &Raster,
        options: &'options DiffOptions,
    ) -> Result<impl Iterator<Item = Result<(usize, Difference), PdfError>> + use<'document, 'review, 'options>, PdfError> {
        let pairs = self.paired().map(|(row, registration)| (row, self.comparison(registration)));
        comparison::compare(self.documents, pairs, raster, options)
    }

    pub fn overlay(&self, appearance: Overlay) -> Result<Document, PdfError> {
        let mut matched = self.paired().map(|(_, registration)| registration).peekable();
        let paired = matched.peek().is_some().then(|| overlay(self.documents, matched, appearance)).transpose()?;
        match paired {
            Some(paired) if paired.page_count() == self.pages.len() => Ok(paired),
            paired => {
                let mut pair_index = 0..;
                let sheets = self
                    .pages
                    .iter()
                    .map(|&entry| {
                        let source = match entry {
                            PageMatch::Paired(_) => paired.as_ref().zip(pair_index.next()).ok_or(PdfError::NoPagePairs)?,
                            PageMatch::Deleted(index) => (self.documents[0], index),
                            PageMatch::Inserted(index) => (self.documents[1], index),
                        };
                        let size = frame(source.0.page(source.1)?).1;
                        Ok(Sheet { size, placements: vec![Placement { source, .. }], intent: Intent::Omit, .. })
                    })
                    .collect::<Result<Vec<_>, PdfError>>()?;
                impose(&NEVec::try_from_vec(sheets).ok_or(PdfError::NoPagePairs)?)
            }
        }
    }
}

struct Profile {
    index: usize,
    signature: u128,
    terms: BTreeSet<u64>,
    ink: Box<[[u8; 3]]>,
    size: Size,
}

impl Profile {
    fn gain(&self, other: &Self, alignment: &Alignment, weights: &HashMap<u64, f64>, total: f64) -> f64 {
        let minimum = alignment.minimum_similarity.get();
        let (lexical, visual, geometry) = match (&self.terms, &other.terms) {
            (left, right) if left.is_empty() || right.is_empty() => (0.0, 1.0 - alignment.scan_size_weight.get(), alignment.scan_size_weight.get()),
            (left, right) => {
                let overlap = left.intersection(right).map(|word| weights[word]).sum::<f64>();
                let geometry = alignment.size_weight.get();
                let text = (1.0 - geometry) * alignment.text_fraction.get();
                (2.0 * text * overlap / total, 1.0 - geometry - text, geometry)
            }
        };
        match lexical + visual + geometry {
            upper if upper <= minimum => 0.0,
            _ => {
                let (difference, signal) = iter::zip(self.ink.as_flattened(), other.ink.as_flattened())
                    .fold((0_u32, 0_u32), |(difference, signal), (&left, &right)| (difference + u32::from(left.abs_diff(right)), signal + u32::from(left.max(right))));
                let similarity = match signal {
                    0 => 0.0,
                    _ => 1.0 - f64::from(difference) / f64::from(signal),
                };
                let ratio = |left: f64, right: f64| left.min(right) / left.max(right).max(f64::MIN_POSITIVE);
                let dimensions = ratio(self.size.width, other.size.width).min(ratio(self.size.height, other.size.height));
                visual.mul_add(similarity, geometry.mul_add(dimensions, lexical - minimum)).min(1.0 - minimum)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PASSAGE_SELECTION]

impl Comparison<'_> {
    fn includes(self, side: usize, passage: &text::Passage<'_>) -> bool {
        let crop = self.registration.area;
        (crop.is_none() && self.ignored.is_empty())
            || passage.regions().any(|[start, _, end, _]| {
                let center = self.registration.transforms[side] * start.midpoint(end);
                crop.is_none_or(|rect| rect.abs().contains(center)) && !self.ignored.iter().any(|rect| rect.abs().contains(center))
            })
    }
}

// --- [PAGE_MATCHING]

fn gaps([old, new]: [Range<usize>; 2], anchors: impl Iterator<Item = Registration>) -> impl Iterator<Item = ([Range<usize>; 2], Option<Registration>)> {
    let boundaries = anchors.map(Some).chain(iter::once(None));
    boundaries.scan([old.start, new.start], move |next, anchor| {
        let end = anchor.map_or([old.end, new.end], |pair| pair.pages);
        let gap = [next[0]..end[0], next[1]..end[1]];
        *next = end.map(|index| index + usize::from(anchor.is_some()));
        Some((gap, anchor))
    })
}

fn signatures(renderer: &mut Renderer<'_>, text: &[Text], span: Range<usize>, alignment: &Alignment) -> Result<Vec<Profile>, PdfError> {
    let mut content = text[text.partition_point(|page| page.index < span.start)..].iter().peekable();
    let mut resizer = Resizer::new();
    let options = ResizeOptions::new().resize_alg(ResizeAlg::Convolution(FilterType::Bilinear)).use_alpha(false);
    let mut thumbnail = RgbaImage::new(0, 0);
    let edge = NonZero::<u32>::from(alignment.grid_edge).get();
    let mut sampled = RgbaImage::new(edge, edge);
    span.map(|index| {
        let page = content.next_if(|page| page.index == index);
        let size = match page {
            Some(page) => page.size,
            None => frame(renderer.document.page(index)?).1,
        };
        renderer.render_fit_into(index, alignment.thumbnail_edge, &mut thumbnail)?;
        resizer.resize(&thumbnail, &mut sampled, &options)?;
        let ink = sampled.pixels().map(|&image::Rgba([red, green, blue, _])| [red, green, blue].map(|sample| u8::MAX - sample)).collect::<Box<[_]>>();
        let canonical = page.map(|page| alignment.matching.key(page.as_ref()));
        let mut digest = Xxh3Default::new();
        Hash::hash(&(&canonical, thumbnail.as_raw(), size.width.to_bits(), size.height.to_bits()), &mut digest);
        let words = canonical.iter().flat_map(|key| key.unicode_words()).map(|word| xxh3_64(word.as_bytes())).collect::<Vec<_>>();
        let phrases = words.array_windows::<3>().map(|phrase| Xxh3DefaultBuilder::new().hash_one(phrase));
        let terms = iter::chain(words.iter().copied(), phrases).unique().k_smallest_relaxed(ink.len()).collect();
        Ok(Profile { index, signature: digest.digest128(), terms, ink, size })
    })
    .collect()
}

fn align([before, after]: [&[Profile]; 2], alignment: &Alignment) -> Vec<[usize; 2]> {
    let minimum = alignment.minimum_similarity;
    let matches = capture_diff_slices_by_key(Algorithm::Myers, before, after, |page| page.signature);
    let runs = matches.iter().filter(|op| op.tag() == DiffTag::Equal);
    let exact = runs.clone().map(|op| op.old_range().len()).sum::<usize>();
    match [before.len() - exact, after.len() - exact] {
        limits if limits.contains(&0) || minimum == NormalizedF64::ONE =>
            runs.flat_map(|op| iter::zip(op.old_range(), op.new_range())).map(|(old, new)| [before[old].index, after[new].index]).collect(),
        _ => {
            let weights = iter::chain(before, after).flat_map(|page| &page.terms).copied().counts().into_iter().map(|(word, count)| (word, (count as f64).sqrt().recip())).collect::<HashMap<_, _>>();
            let total = |page: &Profile| page.terms.iter().map(|term| weights[term]).sum::<f64>();
            let weighted = [before, after].map(|pages| pages.iter().map(|page| (page, total(page))).collect::<Vec<_>>());
            let gain = |&(left, first): &(&Profile, f64), &(right, second): &(&Profile, f64)| match left.signature {
                signature if signature == right.signature => 1.0 - minimum.get(),
                _ => left.gain(right, alignment, &weights, first + second),
            };
            let diagonal = iter::zip(&weighted[0], &weighted[1]).map(|(left, right)| gain(left, right).max(0.0)).sum::<f64>();
            let bound = exact.max((diagonal / (1.0 - minimum.get())).to_int_saturating::<usize>());
            let limits = weighted.each_ref().map(|pages| pages.len().saturating_sub(bound));
            let mut paired = Vec::with_capacity(before.len().min(after.len()));
            best(weighted.each_ref().map(Vec::as_slice), limits, gain, &mut paired);
            paired
        }
    }
}

// --- [SEQUENCE_ALIGNMENT]

fn best([before, after]: [&[(&Profile, f64)]; 2], limits: [usize; 2], gain: impl Fn(&(&Profile, f64), &(&Profile, f64)) -> f64 + Copy, paired: &mut Vec<[usize; 2]>) {
    match (before, after) {
        ([], _) | (_, []) => {}
        ([only], candidates) => {
            let nearest = candidates.iter().rev().map(|page| (page.0.index, gain(only, page))).filter(|&(_, benefit)| benefit > 0.0).max_by(|(_, left), (_, right)| left.total_cmp(right));
            paired.extend(nearest.map(|(index, _)| [only.0.index, index]));
        }
        _ => {
            let pivot = before.len() / 2;
            let forward = scores(before[..pivot].iter(), &after.iter(), limits, gain);
            let reverse = scores(before[pivot..].iter().rev(), &after.iter().rev(), limits, gain);
            let center = pivot.saturating_mul(after.len()) / before.len();
            let cut = iter::zip(forward, reverse.into_iter().rev())
                .map(|(left, right)| left + right)
                .enumerate()
                .max_by(|(first, left), (second, right)| left.total_cmp(right).then_with(|| second.abs_diff(center).cmp(&first.abs_diff(center))))
                .map_or(0, |(index, _)| index);
            best([&before[..pivot], &after[..cut]], limits, gain, paired);
            best([&before[pivot..], &after[cut..]], limits, gain, paired);
        }
    }
}

fn scores<'page, T>(before: impl Iterator<Item = &'page T>, after: &(impl ExactSizeIterator<Item = &'page T> + Clone), [removed, inserted]: [usize; 2], gain: impl Fn(&T, &T) -> f64) -> Vec<f64>
where T: 'page {
    let mut row = vec![0.0_f64; after.len() + 1];
    before.enumerate().for_each(|(index, old)| {
        let start = index.saturating_sub(removed).min(after.len());
        let end = (index + inserted + 1).min(after.len());
        let (mut northwest, mut west) = (row[start], 0.0);
        iter::zip(after.clone().skip(start), &mut row[start + 1..=end]).for_each(|(new, north)| {
            let optimum = north.max(west).max(northwest + gain(old, new));
            (northwest, west) = (*north, optimum);
            *north = optimum;
        });
    });
    row
}
