use crate::puncttable::is_punctuation;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum AutolinkLiteralKind {
    Www,
    Protocol,
    Email,
}

fn char_at(text: &str, ix: usize) -> Option<char> {
    text.get(ix..).and_then(|rest| rest.chars().next())
}

fn char_before(text: &str, ix: usize) -> Option<char> {
    text.get(..ix).and_then(|before| before.chars().next_back())
}

fn is_line_ending_or_space(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\r')
}

fn is_unicode_whitespace(c: char) -> bool {
    is_line_ending_or_space(c) || c.is_whitespace()
}

fn is_gfm_atext(c: char) -> bool {
    c == '+' || c == '-' || c == '.' || c == '_' || c.is_ascii_alphanumeric()
}

fn previous_www(previous: Option<char>) -> bool {
    match previous {
        None => true,
        Some(c) => matches!(c, '(' | '*' | '_' | '[' | ']' | '~') || is_line_ending_or_space(c),
    }
}

fn previous_protocol(previous: Option<char>) -> bool {
    !previous.is_some_and(|c| c.is_ascii_alphabetic())
}

fn previous_email(previous: Option<char>) -> bool {
    !previous.is_some_and(|c| c == '/' || is_gfm_atext(c))
}

fn trail_end(text: &str, mut ix: usize, end: usize) -> bool {
    loop {
        let Some(c) = (if ix < end { char_at(text, ix) } else { None }) else { return true };
        match c {
            '!' | '"' | '\'' | ')' | '*' | ',' | '.' | ':' | ';' | '?' | '_' | '~' => ix += 1,
            '&' => {
                ix += 1;
                let start = ix;
                while ix < end && text.as_bytes()[ix].is_ascii_alphabetic() {
                    ix += 1;
                }
                if ix == start || ix >= end || text.as_bytes()[ix] != b';' {
                    return false;
                }
                ix += 1;
            }
            ']' => {
                ix += 1;
                match if ix < end { char_at(text, ix) } else { None } {
                    None => return true,
                    Some(next) if next == '(' || next == '[' || is_unicode_whitespace(next) => return true,
                    Some(_) => {}
                }
            }
            '<' => return true,
            c if is_unicode_whitespace(c) => return true,
            _ => return false,
        }
    }
}

fn scan_domain(text: &str, mut ix: usize, end: usize) -> Option<usize> {
    let mut underscore_in_last_segment = false;
    let mut underscore_in_last_last_segment = false;
    let mut seen = false;
    while ix < end {
        let c = char_at(text, ix)?;
        if c == '.' || c == '_' {
            if trail_end(text, ix, end) {
                break;
            }
            if c == '_' {
                underscore_in_last_segment = true;
            } else {
                underscore_in_last_last_segment = underscore_in_last_segment;
                underscore_in_last_segment = false;
            }
            ix += 1;
            continue;
        }
        if is_unicode_whitespace(c) || (c != '-' && is_punctuation(c)) {
            break;
        }
        seen = true;
        ix += c.len_utf8();
    }
    if underscore_in_last_last_segment || underscore_in_last_segment || !seen {
        None
    } else {
        Some(ix)
    }
}

fn scan_path(text: &str, mut ix: usize, end: usize) -> usize {
    let mut open = 0usize;
    let mut close = 0usize;
    while ix < end {
        let Some(c) = char_at(text, ix) else { break };
        if c == '(' {
            open += 1;
            ix += 1;
            continue;
        }
        if c == ')' && close < open {
            close += 1;
            ix += 1;
            continue;
        }
        if matches!(c, '!' | '"' | '&' | '\'' | ')' | '*' | ',' | '.' | ':' | ';' | '<' | '?' | ']' | '_' | '~') {
            if trail_end(text, ix, end) {
                break;
            }
            if c == ')' {
                close += 1;
            }
            ix += 1;
            continue;
        }
        if is_unicode_whitespace(c) {
            break;
        }
        ix += c.len_utf8();
    }
    ix
}

fn scan_www(text: &str, start: usize, end: usize) -> Option<usize> {
    let bytes = text.as_bytes();
    if start + 4 > end || !bytes[start..start + 3].eq_ignore_ascii_case(b"www") || bytes[start + 3] != b'.' {
        return None;
    }
    if start + 4 >= end {
        return None;
    }
    let domain_end = scan_domain(text, start, end)?;
    Some(scan_path(text, domain_end, end))
}

fn scan_protocol(text: &str, start: usize, end: usize) -> Option<usize> {
    let bytes = text.as_bytes();
    let mut ix = start;
    while ix < end && ix - start < 5 && bytes[ix].is_ascii_alphabetic() {
        ix += 1;
    }
    let protocol = text[start..ix].to_ascii_lowercase();
    if protocol != "http" && protocol != "https" {
        return None;
    }
    if ix + 3 > end || &bytes[ix..ix + 3] != b"://" {
        return None;
    }
    ix += 3;
    let first = if ix < end { char_at(text, ix)? } else { return None };
    if first.is_control() || is_unicode_whitespace(first) || is_punctuation(first) {
        return None;
    }
    let domain_end = scan_domain(text, ix, end)?;
    Some(scan_path(text, domain_end, end))
}

fn scan_email(text: &str, start: usize, end: usize) -> Option<usize> {
    let bytes = text.as_bytes();
    let mut ix = start;
    while ix < end && is_gfm_atext(bytes[ix] as char) && bytes[ix].is_ascii() {
        ix += 1;
    }
    if ix == start || ix >= end || bytes[ix] != b'@' {
        return None;
    }
    ix += 1;
    let mut data = false;
    let mut dot = false;
    while ix < end {
        let b = bytes[ix];
        if b == b'.' {
            let after = ix + 1;
            if after < end && bytes[after].is_ascii_alphanumeric() {
                dot = true;
                ix += 1;
                continue;
            }
            break;
        }
        if b == b'-' || b == b'_' || b.is_ascii_alphanumeric() {
            data = true;
            ix += 1;
            continue;
        }
        break;
    }
    let last = bytes[ix - 1];
    if data && dot && last.is_ascii_alphabetic() {
        Some(ix)
    } else {
        None
    }
}

pub(crate) fn scan_autolink_literal(text: &str, start: usize, end: usize) -> Option<(usize, AutolinkLiteralKind)> {
    let c = char_at(text, start)?;
    let previous = char_before(text, start);
    if is_gfm_atext(c) && c.is_ascii() && previous_email(previous) {
        if let Some(found) = scan_email(text, start, end) {
            return Some((found, AutolinkLiteralKind::Email));
        }
    }
    if (c == 'h' || c == 'H') && previous_protocol(previous) {
        if let Some(found) = scan_protocol(text, start, end) {
            return Some((found, AutolinkLiteralKind::Protocol));
        }
    }
    if (c == 'w' || c == 'W') && previous_www(previous) {
        if let Some(found) = scan_www(text, start, end) {
            return Some((found, AutolinkLiteralKind::Www));
        }
    }
    None
}
