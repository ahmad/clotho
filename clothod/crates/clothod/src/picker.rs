//! Answering Antigravity's `ask_question` picker by its keys. Pure functions: which answers a
//! picker takes, whether a screen is showing its list, and the bytes for one answer.
//!
//! The picker lists a question's options numbered from 1, then a Write-in line numbered one
//! past the last option. A digit picks that line at once; Write-in opens a text field that
//! Enter submits; Escape skips the question. Only a call with one single-select question is
//! answered: several questions and multi-select are shown, not answered.

use clotho_vt::{encode_key, encode_text, strip_bracketed_paste_markers, InputModes};

/// The highest line of the picker a single digit reaches.
const MAX_DIGIT: usize = 9;

/// The longest Write-in answer, in chars.
pub const TEXT_MAX: usize = 512;

/// One answer to the picker's question.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Answer<'a> {
    /// The option with this number, from 1.
    Option(usize),
    /// A Write-in answer.
    Text(&'a str),
    /// No answer.
    Skip,
}

/// The ways a picker can be answered (`"option"`, `"text"`, `"skip"`), given how many questions
/// the call has, how many options the first has, and whether it is multi-select. Empty when it
/// can't be answered at all: more than one question, or multi-select. `"text"` needs the
/// Write-in line's number, one past the options, to be a single digit.
pub fn ways(count: usize, options: usize, multi: bool) -> Vec<&'static str> {
    if count != 1 || multi {
        return Vec::new();
    }
    let mut w = Vec::new();
    if options >= 1 {
        w.push("option");
    }
    if options + 1 <= MAX_DIGIT {
        w.push("text");
    }
    w.push("skip");
    w
}

/// Whether `screen` (a pane's visible lines) shows the picker's list for a call's only
/// question: a line starts with `Question 1/1:`, the footer offers `esc Skip`, and nothing
/// offers `esc Back` (the Write-in field, where a digit would be typed as text).
pub fn showing(screen: &[String]) -> bool {
    screen.iter().any(|l| l.trim().starts_with("Question 1/1:"))
        && screen.iter().any(|l| l.contains("esc Skip"))
        && !screen.iter().any(|l| l.contains("esc Back"))
}

/// The bytes that give answer `a` to a picker listing `options` options, for an application in
/// `modes`. An option is its digit alone; a skip is Escape; a Write-in is the Write-in line's
/// digit, the text, then Enter. The text has its control characters turned into spaces (after
/// any bracketed-paste markers are stripped) and is trimmed. Err says why an answer can't be
/// keyed: an option that isn't listed or is past 9, a Write-in line past 9, or text that is
/// empty or longer than [`TEXT_MAX`].
pub fn keys(modes: InputModes, options: usize, a: &Answer) -> Result<Vec<u8>, &'static str> {
    match *a {
        Answer::Option(n) => {
            if n == 0 || n > options {
                return Err("no such option");
            }
            if n > MAX_DIGIT {
                return Err("only options 1 to 9 can be picked");
            }
            Ok(vec![digit(n)])
        }
        Answer::Skip => encode_key(modes, "escape").map_err(|_| "no escape key"),
        Answer::Text(text) => {
            let line = options + 1;
            if line > MAX_DIGIT {
                return Err("this question has too many options for a written answer");
            }
            let clean: String = strip_bracketed_paste_markers(text).chars().map(|c| if c.is_control() { ' ' } else { c }).collect();
            let clean = clean.trim();
            if clean.is_empty() {
                return Err("the answer is empty");
            }
            if clean.chars().count() > TEXT_MAX {
                return Err("the answer is too long");
            }
            let mut out = vec![digit(line)];
            out.extend(encode_text(modes, clean, true));
            out.extend(encode_key(modes, "enter").map_err(|_| "no enter key")?);
            Ok(out)
        }
    }
}

/// The ASCII digit for a picker line, 1 to 9.
fn digit(n: usize) -> u8 {
    debug_assert!((1..=MAX_DIGIT).contains(&n));
    b'0' + n as u8
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ways_by_picker() {
        assert_eq!(ways(1, 3, false), ["option", "text", "skip"]);
        assert_eq!(ways(1, 8, false), ["option", "text", "skip"]);
        // Write-in would be line 10: no single digit reaches it.
        assert_eq!(ways(1, 9, false), ["option", "skip"]);
        assert_eq!(ways(1, 11, false), ["option", "skip"]);
        assert_eq!(ways(1, 0, false), ["text", "skip"]);
        assert!(ways(1, 3, true).is_empty());
        assert!(ways(3, 3, false).is_empty());
        assert!(ways(0, 0, false).is_empty());
    }

    #[test]
    fn keys_exact_bytes() {
        let plain = InputModes::default();
        let kitty = InputModes { kitty: 1, ..plain };
        let paste = InputModes { bracketed_paste: true, ..plain };
        assert_eq!(keys(plain, 3, &Answer::Option(2)).unwrap(), b"2");
        assert_eq!(keys(kitty, 3, &Answer::Option(2)).unwrap(), b"2");
        assert_eq!(keys(plain, 11, &Answer::Option(9)).unwrap(), b"9");
        assert_eq!(keys(plain, 3, &Answer::Skip).unwrap(), b"\x1b");
        assert_eq!(keys(kitty, 3, &Answer::Skip).unwrap(), b"\x1b[27u");
        assert_eq!(keys(paste, 3, &Answer::Text("hi")).unwrap(), b"4\x1b[200~hi\x1b[201~\r");
        assert_eq!(keys(plain, 3, &Answer::Text("hi")).unwrap(), b"4hi\r");
        assert_eq!(keys(plain, 0, &Answer::Text("hi")).unwrap(), b"1hi\r");
        assert_eq!(keys(plain, 8, &Answer::Text("hi")).unwrap(), b"9hi\r");
        // Control characters become spaces, and the ends are trimmed: nothing in the text can
        // press a key of its own.
        assert_eq!(keys(plain, 3, &Answer::Text("  a\nb\tc\x1b \r\n")).unwrap(), b"4a b c\r");
        assert_eq!(keys(plain, 3, &Answer::Text("caf\u{e9} \u{2713}")).unwrap(), "4caf\u{e9} \u{2713}\r".as_bytes());
        // Embedded paste markers are stripped, nested ones too, with or without bracketed paste.
        assert_eq!(keys(paste, 3, &Answer::Text("a\x1b[201~b\x1b[200~c")).unwrap(), b"4\x1b[200~abc\x1b[201~\r");
        assert_eq!(keys(paste, 3, &Answer::Text("a\x1b[20\x1b[201~1~b")).unwrap(), b"4\x1b[200~ab\x1b[201~\r");
        assert_eq!(keys(paste, 3, &Answer::Text("a\u{9b}201~b")).unwrap(), b"4\x1b[200~ab\x1b[201~\r");
        assert_eq!(keys(plain, 3, &Answer::Text("a\x1b[201~b")).unwrap(), b"4ab\r");
        let long = "x".repeat(TEXT_MAX);
        assert_eq!(keys(plain, 3, &Answer::Text(&long)).unwrap().len(), TEXT_MAX + 2);
    }

    #[test]
    fn keys_refusals() {
        let m = InputModes::default();
        assert!(keys(m, 11, &Answer::Option(10)).is_err());
        assert!(keys(m, 3, &Answer::Option(0)).is_err());
        assert!(keys(m, 3, &Answer::Option(4)).is_err());
        assert!(keys(m, 0, &Answer::Option(1)).is_err());
        assert!(keys(m, 9, &Answer::Text("hi")).is_err());
        assert!(keys(m, 11, &Answer::Text("hi")).is_err());
        assert!(keys(m, 3, &Answer::Text("")).is_err());
        assert!(keys(m, 3, &Answer::Text(" \n\t\x1b")).is_err());
        assert!(keys(m, 3, &Answer::Text("\x1b[200~\x1b[201~")).is_err());
        assert!(keys(m, 3, &Answer::Text(&"x".repeat(TEXT_MAX + 1))).is_err());
    }

    fn screen(lines: &[&str]) -> Vec<String> {
        lines.iter().map(|l| l.to_string()).collect()
    }

    /// The screens are agy 1.5.27's, as clothod's vt read them in a hand run.
    #[test]
    fn showing_is_the_list_page_only() {
        let footer = "esc to cancel                                    Gemini 3.1 Pro \u{b7} low";
        let list = screen(&[
            "> set up a notes app",
            "",
            "? Which database should the notes app use?",
            "",
            "Question",
            "\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}",
            "",
            "Question 1/1: Which database should the notes app use?",
            "",
            "> 1. (Recommended) SQLite",
            "  2. PostgreSQL",
            "  3. Plain JSON files",
            "  4. Write-in...",
            "",
            "  \u{2191}/\u{2193} Navigate \u{b7} enter Select \u{b7} esc Skip",
            footer,
        ]);
        assert!(showing(&list));
        // Back from the Write-in field with Escape: the list again, the highlight on Write-in.
        // A digit still picks its line there.
        let back = screen(&[
            "Question 1/1: Which database should the notes app use?",
            "",
            "  1. (Recommended) SQLite",
            "  2. PostgreSQL",
            "  3. Plain JSON files",
            "> 4. Write-in...",
            "",
            "  \u{2191}/\u{2193} Navigate \u{b7} enter Write-in \u{b7} esc Skip",
            footer,
        ]);
        assert!(showing(&back));
        // The Write-in field: a digit here would be typed into the answer.
        let write_in = screen(&[
            "Question 1/1: Which database should the notes app use?",
            "",
            "  1. (Recommended) SQLite",
            "  2. PostgreSQL",
            "  3. Plain JSON files",
            "> 4. Write-in...",
            "",
            "  Your answer:",
            "",
            "",
            "  enter Submit \u{b7} esc Back",
            footer,
        ]);
        assert!(!showing(&write_in));
        // Both footers at once is not the list either.
        let mut both = list.clone();
        both.push("  esc Back".into());
        assert!(!showing(&both));
        // One of several questions: the first, and a later one.
        let first = screen(&["Question 1/3: Which language?", "", "> 1. (Recommended) Rust", "  2. Go", "  3. Python", "  4. Write-in...", "", "  \u{2191}/\u{2193} Navigate \u{b7} \u{2192} Next \u{b7} enter Select \u{b7} esc Skip", footer]);
        assert!(!showing(&first));
        let second = screen(&["Question 2/3: Which license?", "", "> 1. MIT", "  2. Apache-2.0", "  3. Write-in...", "", "  \u{2191}/\u{2193} Navigate \u{b7} \u{2190} Back \u{b7} \u{2192} Next \u{b7} enter Select \u{b7} esc Skip", footer]);
        assert!(!showing(&second));
        // A multi-select list is a list page too: `ways` is what refuses it.
        let multi = screen(&["Question 1/1: Which checks should run before a merge?", "", "> 1. [ ] Unit tests", "  2. [ ] Lint", "  3. Write-in...", "", "  \u{2191}/\u{2193} Navigate \u{b7} space Toggle \u{b7} enter Submit \u{b7} esc Skip", footer]);
        assert!(showing(&multi));
        assert!(ways(1, 2, true).is_empty());
        // Answered: the picker is gone.
        assert!(!showing(&screen(&["? Which database should the notes app use?", "> PostgreSQL", "", "  ok", "", ">", "? for shortcuts"])));
        // The heading must start its line, and the footer must be there.
        assert!(!showing(&screen(&["  I asked: Question 1/1: Which?", "  esc Skip"])));
        assert!(!showing(&screen(&["  Question 1/1: Which?", "  > 1. A"])));
        assert!(!showing(&screen(&["  esc Skip"])));
        assert!(!showing(&screen(&[])));
        assert!(!showing(&screen(&["", "   ", ""])));
    }
}
