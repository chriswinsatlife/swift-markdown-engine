use pulldown_cmark::{Alignment, BlockQuoteKind, CodeBlockKind, Event, LinkType, MetadataBlockKind, Options, Parser, Tag, TagEnd};

const OPTION_TABLES: u32 = 1;
const OPTION_FOOTNOTES: u32 = 2;
const OPTION_STRIKETHROUGH: u32 = 4;
const OPTION_TASKLISTS: u32 = 8;
const OPTION_FRONT_MATTER: u32 = 16;
const OPTION_MATH: u32 = 32;
const OPTION_GFM_ALERTS: u32 = 64;
const OPTION_WIKILINKS: u32 = 128;
const OPTION_AUTOLINK_LITERALS: u32 = 256;
const OPTION_SINGLE_TILDE_SUBSCRIPT: u32 = 512;

const RECORD_START: u32 = 1;
const RECORD_END: u32 = 2;
const RECORD_TEXT: u32 = 3;
const RECORD_CODE: u32 = 4;
const RECORD_HTML: u32 = 5;
const RECORD_INLINE_HTML: u32 = 6;
const RECORD_SOFT_BREAK: u32 = 7;
const RECORD_HARD_BREAK: u32 = 8;
const RECORD_RULE: u32 = 9;
const RECORD_TASK_MARKER: u32 = 10;
const RECORD_FOOTNOTE_REFERENCE: u32 = 11;
const RECORD_INLINE_MATH: u32 = 12;
const RECORD_DISPLAY_MATH: u32 = 13;
const RECORD_TABLE_ALIGNMENT: u32 = 14;
const RECORD_LINK_TITLE: u32 = 15;

const TAG_PARAGRAPH: u32 = 1;
const TAG_HEADING: u32 = 2;
const TAG_BLOCK_QUOTE: u32 = 3;
const TAG_CODE_BLOCK: u32 = 4;
const TAG_HTML_BLOCK: u32 = 5;
const TAG_LIST: u32 = 6;
const TAG_ITEM: u32 = 7;
const TAG_FOOTNOTE_DEFINITION: u32 = 8;
const TAG_TABLE: u32 = 9;
const TAG_TABLE_HEAD: u32 = 10;
const TAG_TABLE_ROW: u32 = 11;
const TAG_TABLE_CELL: u32 = 12;
const TAG_EMPHASIS: u32 = 13;
const TAG_STRONG: u32 = 14;
const TAG_STRIKETHROUGH: u32 = 15;
const TAG_LINK: u32 = 16;
const TAG_IMAGE: u32 = 17;
const TAG_METADATA_BLOCK: u32 = 18;
const TAG_DEFINITION_LIST: u32 = 19;
const TAG_DEFINITION_LIST_TITLE: u32 = 20;
const TAG_DEFINITION_LIST_DEFINITION: u32 = 21;
const TAG_SUPERSCRIPT: u32 = 22;
const TAG_SUBSCRIPT: u32 = 23;

#[repr(C)]
pub struct MarkdownSyntaxRecord {
    record_type: u32,
    tag: u32,
    start: u32,
    end: u32,
    first_value: u32,
    second_value: u32,
    string_start: u32,
    string_length: u32,
}

#[repr(C)]
pub struct MarkdownSyntaxParseResult {
    records: *mut MarkdownSyntaxRecord,
    record_count: usize,
    strings: *mut u8,
    strings_length: usize,
}

fn parser_options(options: u32) -> Options {
    let mut result = Options::empty();
    if options & OPTION_TABLES != 0 { result |= Options::ENABLE_TABLES; }
    if options & OPTION_FOOTNOTES != 0 { result |= Options::ENABLE_FOOTNOTES; }
    if options & OPTION_STRIKETHROUGH != 0 { result |= Options::ENABLE_STRIKETHROUGH; }
    if options & OPTION_TASKLISTS != 0 { result |= Options::ENABLE_TASKLISTS; }
    if options & OPTION_FRONT_MATTER != 0 { result |= Options::ENABLE_YAML_STYLE_METADATA_BLOCKS | Options::ENABLE_PLUSES_DELIMITED_METADATA_BLOCKS; }
    if options & OPTION_MATH != 0 { result |= Options::ENABLE_MATH; }
    if options & OPTION_GFM_ALERTS != 0 { result |= Options::ENABLE_GFM; }
    if options & OPTION_WIKILINKS != 0 { result |= Options::ENABLE_WIKILINKS; }
    if options & OPTION_AUTOLINK_LITERALS != 0 { result |= Options::ENABLE_GFM_AUTOLINK_LITERALS; }
    if options & OPTION_SINGLE_TILDE_SUBSCRIPT != 0 { result |= Options::ENABLE_SUBSCRIPT; }
    result
}

fn block_quote_kind(kind: Option<BlockQuoteKind>) -> u32 {
    match kind {
        None => 0,
        Some(BlockQuoteKind::Note) => 1,
        Some(BlockQuoteKind::Tip) => 2,
        Some(BlockQuoteKind::Important) => 3,
        Some(BlockQuoteKind::Warning) => 4,
        Some(BlockQuoteKind::Caution) => 5,
    }
}

fn link_type(kind: LinkType) -> u32 {
    match kind {
        LinkType::Inline => 1,
        LinkType::Reference => 2,
        LinkType::ReferenceUnknown => 3,
        LinkType::Collapsed => 4,
        LinkType::CollapsedUnknown => 5,
        LinkType::Shortcut => 6,
        LinkType::ShortcutUnknown => 7,
        LinkType::Autolink => 8,
        LinkType::Email => 9,
        LinkType::WikiLink { has_pothole } => if has_pothole { 11 } else { 10 },
    }
}

struct Writer {
    records: Vec<MarkdownSyntaxRecord>,
    strings: Vec<u8>,
}

impl Writer {
    fn push(&mut self, record_type: u32, tag: u32, range: &std::ops::Range<usize>, first_value: u32, second_value: u32, string: Option<&str>) {
        let (string_start, string_length) = match string {
            Some(value) => {
                let start = self.strings.len() as u32;
                self.strings.extend_from_slice(value.as_bytes());
                (start, value.len() as u32)
            }
            None => (0, 0),
        };
        self.records.push(MarkdownSyntaxRecord { record_type, tag, start: range.start as u32, end: range.end as u32, first_value, second_value, string_start, string_length });
    }
}

fn tag_record(tag: &Tag) -> (u32, u32, u32, Option<String>) {
    match tag {
        Tag::Paragraph => (TAG_PARAGRAPH, 0, 0, None),
        Tag::Heading { level, .. } => (TAG_HEADING, *level as u32, 0, None),
        Tag::BlockQuote(kind) => (TAG_BLOCK_QUOTE, block_quote_kind(*kind), 0, None),
        Tag::CodeBlock(CodeBlockKind::Indented) => (TAG_CODE_BLOCK, 0, 0, None),
        Tag::CodeBlock(CodeBlockKind::Fenced(info)) => (TAG_CODE_BLOCK, 1, 0, Some(info.to_string())),
        Tag::HtmlBlock => (TAG_HTML_BLOCK, 0, 0, None),
        Tag::List(None) => (TAG_LIST, 0, 0, None),
        Tag::List(Some(start)) => (TAG_LIST, 1, (*start).min(u32::MAX as u64) as u32, None),
        Tag::Item => (TAG_ITEM, 0, 0, None),
        Tag::FootnoteDefinition(label) => (TAG_FOOTNOTE_DEFINITION, 0, 0, Some(label.to_string())),
        Tag::DefinitionList => (TAG_DEFINITION_LIST, 0, 0, None),
        Tag::DefinitionListTitle => (TAG_DEFINITION_LIST_TITLE, 0, 0, None),
        Tag::DefinitionListDefinition => (TAG_DEFINITION_LIST_DEFINITION, 0, 0, None),
        Tag::Table(alignments) => (TAG_TABLE, alignments.len() as u32, 0, None),
        Tag::TableHead => (TAG_TABLE_HEAD, 0, 0, None),
        Tag::TableRow => (TAG_TABLE_ROW, 0, 0, None),
        Tag::TableCell => (TAG_TABLE_CELL, 0, 0, None),
        Tag::Emphasis => (TAG_EMPHASIS, 0, 0, None),
        Tag::Strong => (TAG_STRONG, 0, 0, None),
        Tag::Strikethrough => (TAG_STRIKETHROUGH, 0, 0, None),
        Tag::Superscript => (TAG_SUPERSCRIPT, 0, 0, None),
        Tag::Subscript => (TAG_SUBSCRIPT, 0, 0, None),
        Tag::Link { link_type: kind, dest_url, .. } => (TAG_LINK, link_type(*kind), 0, Some(dest_url.to_string())),
        Tag::Image { link_type: kind, dest_url, .. } => (TAG_IMAGE, link_type(*kind), 0, Some(dest_url.to_string())),
        Tag::MetadataBlock(MetadataBlockKind::YamlStyle) => (TAG_METADATA_BLOCK, 0, 0, None),
        Tag::MetadataBlock(MetadataBlockKind::PlusesStyle) => (TAG_METADATA_BLOCK, 1, 0, None),
    }
}

fn end_tag(tag: &TagEnd) -> u32 {
    match tag {
        TagEnd::Paragraph => TAG_PARAGRAPH,
        TagEnd::Heading(_) => TAG_HEADING,
        TagEnd::BlockQuote(_) => TAG_BLOCK_QUOTE,
        TagEnd::CodeBlock => TAG_CODE_BLOCK,
        TagEnd::HtmlBlock => TAG_HTML_BLOCK,
        TagEnd::List(_) => TAG_LIST,
        TagEnd::Item => TAG_ITEM,
        TagEnd::FootnoteDefinition => TAG_FOOTNOTE_DEFINITION,
        TagEnd::DefinitionList => TAG_DEFINITION_LIST,
        TagEnd::DefinitionListTitle => TAG_DEFINITION_LIST_TITLE,
        TagEnd::DefinitionListDefinition => TAG_DEFINITION_LIST_DEFINITION,
        TagEnd::Table => TAG_TABLE,
        TagEnd::TableHead => TAG_TABLE_HEAD,
        TagEnd::TableRow => TAG_TABLE_ROW,
        TagEnd::TableCell => TAG_TABLE_CELL,
        TagEnd::Emphasis => TAG_EMPHASIS,
        TagEnd::Strong => TAG_STRONG,
        TagEnd::Strikethrough => TAG_STRIKETHROUGH,
        TagEnd::Superscript => TAG_SUPERSCRIPT,
        TagEnd::Subscript => TAG_SUBSCRIPT,
        TagEnd::Link => TAG_LINK,
        TagEnd::Image => TAG_IMAGE,
        TagEnd::MetadataBlock(_) => TAG_METADATA_BLOCK,
    }
}

fn alignment(value: &Alignment) -> u32 {
    match value {
        Alignment::None => 0,
        Alignment::Left => 1,
        Alignment::Center => 2,
        Alignment::Right => 3,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn markdown_syntax_parse(utf8: *const u8, length: usize, options: u32) -> MarkdownSyntaxParseResult {
    let bytes: &[u8] = if utf8.is_null() || length == 0 { &[] } else { unsafe { std::slice::from_raw_parts(utf8, length) } };
    let text = String::from_utf8_lossy(bytes);
    let mut writer = Writer { records: Vec::new(), strings: Vec::new() };
    for (event, range) in Parser::new_ext(&text, parser_options(options)).into_offset_iter() {
        match event {
            Event::Start(tag) => {
                if let Tag::Table(alignments) = &tag {
                    let (kind, first, second, string) = tag_record(&tag);
                    writer.push(RECORD_START, kind, &range, first, second, string.as_deref());
                    for value in alignments { writer.push(RECORD_TABLE_ALIGNMENT, 0, &range, alignment(value), 0, None); }
                    continue;
                }
                let title = match &tag {
                    Tag::Link { title, .. } | Tag::Image { title, .. } if !title.is_empty() => Some(title.to_string()),
                    _ => None,
                };
                let (kind, first, second, string) = tag_record(&tag);
                writer.push(RECORD_START, kind, &range, first, second, string.as_deref());
                if let Some(title) = title { writer.push(RECORD_LINK_TITLE, kind, &range, 0, 0, Some(&title)); }
            }
            Event::End(tag) => writer.push(RECORD_END, end_tag(&tag), &range, 0, 0, None),
            Event::Text(value) => writer.push(RECORD_TEXT, 0, &range, 0, 0, Some(&value)),
            Event::Code(value) => writer.push(RECORD_CODE, 0, &range, 0, 0, Some(&value)),
            Event::Html(value) => writer.push(RECORD_HTML, 0, &range, 0, 0, Some(&value)),
            Event::InlineHtml(value) => writer.push(RECORD_INLINE_HTML, 0, &range, 0, 0, Some(&value)),
            Event::SoftBreak => writer.push(RECORD_SOFT_BREAK, 0, &range, 0, 0, None),
            Event::HardBreak => writer.push(RECORD_HARD_BREAK, 0, &range, 0, 0, None),
            Event::Rule => writer.push(RECORD_RULE, 0, &range, 0, 0, None),
            Event::TaskListMarker(checked) => writer.push(RECORD_TASK_MARKER, 0, &range, checked as u32, 0, None),
            Event::FootnoteReference(label) => writer.push(RECORD_FOOTNOTE_REFERENCE, 0, &range, 0, 0, Some(&label)),
            Event::InlineMath(value) => writer.push(RECORD_INLINE_MATH, 0, &range, 0, 0, Some(&value)),
            Event::DisplayMath(value) => writer.push(RECORD_DISPLAY_MATH, 0, &range, 0, 0, Some(&value)),
        }
    }
    let mut records = writer.records.into_boxed_slice();
    let mut strings = writer.strings.into_boxed_slice();
    let result = MarkdownSyntaxParseResult { records: records.as_mut_ptr(), record_count: records.len(), strings: strings.as_mut_ptr(), strings_length: strings.len() };
    std::mem::forget(records);
    std::mem::forget(strings);
    result
}

#[unsafe(no_mangle)]
pub extern "C" fn markdown_syntax_parse_result_free(result: MarkdownSyntaxParseResult) {
    unsafe {
        if !result.records.is_null() { drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(result.records, result.record_count))); }
        if !result.strings.is_null() { drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(result.strings, result.strings_length))); }
    }
}
