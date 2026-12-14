//! Answering Antigravity's `ask_question` picker by its keys. Pure functions: which page of
//! the picker a screen shows, which answers that page takes, and the bytes for one answer.
//!
//! A call asks one question or several, and the picker shows them one page at a time under a
//! heading `Question i/N:`. A page lists its question's options numbered from 1, then a
//! Write-in line numbered one past the last option. Every question is answered on its own
//! page, single-select and multi-select alike:
//!
//! - On a single-select page a digit selects that line and moves on to the next question.
//!   The Write-in line's digit opens a text field instead, which Enter submits.
//! - On a multi-select page each option has a box (`[ ]`, `[x]`) and a digit toggles its
//!   box. Enter submits the checked boxes and moves on.
//! - A digit acts on its own line wherever the highlight is, and takes the highlight there.
//!   So an answer's keys mean the same with the highlight on the Write-in line, where the
//!   footer reads `enter Write-in`: a single-select's digit selects at once, and a
//!   multi-select's first digit moves the highlight to its option (the footer reads
//!   `enter Submit` again) before the Enter that ends the same write. Checked against agy
//!   1.5.27 (`page_with_the_highlight_on_write_in`).
//! - Escape skips that question only, and moves on like an answer does.
//! - There is no review page: the last question's answer (or skip) submits the whole call.
//!
//! A Write-in on a multi-select page is not keyed from here: it stays in the terminal.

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
    /// These options of a multi-select question, each numbered from 1, in any order.
    Options(&'a [usize]),
    /// A Write-in answer.
    Text(&'a str),
    /// No answer.
    Skip,
}

/// What a list page's option lines show of multi-select boxes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Boxes {
    /// No option line has a box: a single-select page.
    None,
    /// Every option has its line on screen, once, with an empty box `[ ]`.
    Clear,
    /// Some option's box is checked, `[x]`.
    Checked,
    /// There are boxes and none is checked, but not every option's line is there exactly
    /// once: the list is longer than the screen, or the lines don't match the question.
    Unclear,
}

/// The list page a screen shows: which question of how many, and its boxes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Page {
    /// The question showing, from 1.
    pub index: usize,
    /// How many questions the call has.
    pub count: usize,
    pub boxes: Boxes,
}

/// The start of every list page's footer (up/down arrows, then `Navigate`). The rest of the
/// footer changes with the page (Next, Back, `space Toggle`, `enter Select`, `enter Write-in`,
/// `enter Submit All`) and its end, `esc Skip`, is cut off in a pane narrower than the footer.
const LIST_FOOTER: &str = "\u{2191}/\u{2193} Navigate";

/// A run of ASCII digits as a number.
fn number(s: &str) -> Option<usize> {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse().ok()
}

/// `Question i/N:` at the very start of `line`, as `(i, N)` with 1 <= i <= N.
fn heading(line: &str) -> Option<(usize, usize)> {
    let (i, rest) = line.strip_prefix("Question ")?.split_once('/')?;
    let (n, _) = rest.split_once(':')?;
    let (i, n) = (number(i)?, number(n)?);
    (1 <= i && i <= n).then_some((i, n))
}

/// An option line with a box, `> N. [ ] label` or `  N. [x] label`, the box directly after
/// the number: `(N, checked)`.
fn boxed(line: &str) -> Option<(usize, bool)> {
    let rest = line.strip_prefix("> ").or_else(|| line.strip_prefix("  "))?;
    let (n, rest) = rest.split_once(". ")?;
    let n = number(n)?;
    let (checked, rest) = match (rest.strip_prefix("[ ]"), rest.strip_prefix("[x]")) {
        (Some(r), _) => (false, r),
        (_, Some(r)) => (true, r),
        _ => return None,
    };
    (rest.is_empty() || rest.starts_with(' ')).then_some((n, checked))
}

/// The list page `screen` (a pane's visible lines) shows, for a question with `options`
/// options. Some only for a list page, where a digit acts on its line:
///
/// - exactly one line starts, at its first column, with `Question i/N:` (1 <= i <= N). A
///   heading quoted further into a line (an answer the picker drew, or prose) is not one, and
///   two headings prove nothing;
/// - a line below it is the list footer, which starts with the arrows and `Navigate`. Only the
///   start is read: a narrow pane cuts the footer's end;
/// - nothing on the screen is the Write-in field, where a digit would be typed as text: no
///   line has `esc Back`, none starts `enter Submit`, none starts `Your answer:`.
///
/// `boxes` is read from the lines below the heading (see [`Boxes`]). No option's text is
/// returned or kept.
pub fn page(screen: &[String], options: usize) -> Option<Page> {
    let mut headings = screen.iter().enumerate().filter_map(|(at, l)| heading(l).map(|h| (at, h)));
    let (at, (index, count)) = headings.next()?;
    if headings.next().is_some() {
        return None;
    }
    let below = &screen[at + 1..];
    if !below.iter().any(|l| l.trim().starts_with(LIST_FOOTER)) {
        return None;
    }
    let write_in = |l: &String| {
        let t = l.trim();
        l.contains("esc Back") || t.starts_with("enter Submit") || t.starts_with("Your answer:")
    };
    if screen.iter().any(write_in) {
        return None;
    }
    let lines: Vec<(usize, bool)> = below.iter().filter_map(|l| boxed(l)).collect();
    let boxes = if lines.is_empty() {
        Boxes::None
    } else if lines.iter().any(|&(_, checked)| checked) {
        Boxes::Checked
    } else if lines.len() == options && (1..=options).all(|n| lines.iter().filter(|&&(m, _)| m == n).count() == 1) {
        Boxes::Clear
    } else {
        Boxes::Unclear
    };
    Some(Page { index, count, boxes })
}

/// The ways the legacy `question.answer` offers (`"option"`, `"text"`, `"skip"`), given how many
/// questions the call has, how many options the first has, and whether it is multi-select.
/// Empty when the call isn't one single-select question: those are answered a step at a time
/// ([`step_ways`]). `"text"` needs the Write-in line's number, one past the options, to be a
/// single digit.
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

/// The ways one question's page can be answered (`"option"`, `"options"`, `"text"`, `"skip"`),
/// given how many options the question has, whether it is multi-select, and the boxes its page
/// shows ([`page`]). Empty when the page can't be answered from here.
///
/// - Single-select: `"option"`, `"text"` when the Write-in line's number, one past the
///   options, is a single digit, and `"skip"`. Nothing when the page has boxes: it is not the
///   single-select page the question described.
/// - Multi-select: `"options"` and `"skip"` when every box is on screen and empty (a digit
///   toggles, so only a known start gives a known end); `"skip"` alone when a box is checked
///   or a line is missing; nothing when the page has no boxes. Never `"text"`.
pub fn step_ways(options: usize, multi: bool, boxes: Boxes) -> Vec<&'static str> {
    if multi {
        return match boxes {
            Boxes::Clear => vec!["options", "skip"],
            Boxes::Checked | Boxes::Unclear => vec!["skip"],
            Boxes::None => Vec::new(),
        };
    }
    if boxes != Boxes::None {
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

/// Whether `screen` (a pane's visible lines) shows the list page of a call's only question
/// ([`page`] with `Question 1/1:`): the heading starts its line at the first column, the list
/// footer is below it (read by its start, so a narrow pane that cuts `esc Skip` off still
/// counts), and nothing is the Write-in field (`esc Back`, `enter Submit`, `Your answer:`),
/// where a digit would be typed as text.
pub fn showing(screen: &[String]) -> bool {
    page(screen, 0).is_some_and(|p| p.index == 1 && p.count == 1)
}

/// The bytes that give answer `a` to a picker listing `options` options, for an application in
/// `modes`. An option is its digit alone; a multi-select's options are their digits in
/// ascending order, then Enter; a skip is Escape; a Write-in is the Write-in line's digit, the
/// text as a bracketed paste, then Enter. Each key is encoded for `modes`, as `pane.keys` does
/// it, and an answer's keys come back as one run of bytes, for one write. The text has its
/// control characters turned into spaces (after any bracketed-paste markers are stripped) and
/// is trimmed. Err says why an answer can't be keyed: an option that isn't listed or is past
/// 9, a multi-select answer with no option or with one twice, a Write-in line past 9, text
/// that is empty or longer than [`TEXT_MAX`], or a Write-in for an application that has
/// bracketed paste off (only the bracketed path was checked against agy itself; typed text is
/// not sent).
pub fn keys(modes: InputModes, options: usize, a: &Answer) -> Result<Vec<u8>, &'static str> {
    match *a {
        Answer::Option(n) => {
            if n == 0 || n > options {
                return Err("no such option");
            }
            if n > MAX_DIGIT {
                return Err("only options 1 to 9 can be picked");
            }
            digit(modes, n)
        }
        Answer::Options(picked) => {
            if picked.is_empty() {
                return Err("pick at least one option, or skip");
            }
            let mut sorted = picked.to_vec();
            sorted.sort_unstable();
            if sorted[0] == 0 || sorted[sorted.len() - 1] > options {
                return Err("no such option");
            }
            if sorted[sorted.len() - 1] > MAX_DIGIT {
                return Err("only options 1 to 9 can be picked");
            }
            if sorted.windows(2).any(|w| w[0] == w[1]) {
                return Err("an option is picked twice");
            }
            let mut out = Vec::new();
            for n in sorted {
                out.extend(digit(modes, n)?);
            }
            out.extend(encode_key(modes, "enter").map_err(|_| "no enter key")?);
            Ok(out)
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
            if !modes.bracketed_paste {
                return Err("a written answer needs bracketed paste, which the application has off");
            }
            let mut out = digit(modes, line)?;
            out.extend(encode_text(modes, clean, true));
            out.extend(encode_key(modes, "enter").map_err(|_| "no enter key")?);
            Ok(out)
        }
    }
}

/// The digit key for a picker line, 1 to 9, as the application's keyboard modes want it.
fn digit(modes: InputModes, n: usize) -> Result<Vec<u8>, &'static str> {
    if !(1..=MAX_DIGIT).contains(&n) {
        return Err("only lines 1 to 9 have a digit");
    }
    encode_key(modes, &n.to_string()).map_err(|_| "no digit key")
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
        let plain = InputModes { bracketed_paste: true, ..InputModes::default() };
        let kitty = InputModes { kitty: 1, ..plain };
        assert_eq!(keys(plain, 3, &Answer::Option(2)).unwrap(), b"2");
        assert_eq!(keys(kitty, 3, &Answer::Option(2)).unwrap(), b"2");
        assert_eq!(keys(plain, 11, &Answer::Option(9)).unwrap(), b"9");
        assert_eq!(keys(plain, 3, &Answer::Skip).unwrap(), b"\x1b");
        assert_eq!(keys(kitty, 3, &Answer::Skip).unwrap(), b"\x1b[27u");
        // Options and skips don't need bracketed paste.
        assert_eq!(keys(InputModes::default(), 3, &Answer::Option(3)).unwrap(), b"3");
        assert_eq!(keys(InputModes::default(), 3, &Answer::Skip).unwrap(), b"\x1b");
        assert_eq!(keys(plain, 3, &Answer::Text("hi")).unwrap(), b"4\x1b[200~hi\x1b[201~\r");
        assert_eq!(keys(plain, 0, &Answer::Text("hi")).unwrap(), b"1\x1b[200~hi\x1b[201~\r");
        assert_eq!(keys(plain, 8, &Answer::Text("hi")).unwrap(), b"9\x1b[200~hi\x1b[201~\r");
        // Control characters become spaces, and the ends are trimmed: nothing in the text can
        // press a key of its own.
        assert_eq!(keys(plain, 3, &Answer::Text("  a\nb\tc\x1b \r\n")).unwrap(), b"4\x1b[200~a b c\x1b[201~\r");
        assert_eq!(keys(plain, 3, &Answer::Text("caf\u{e9} \u{2713}")).unwrap(), "4\x1b[200~caf\u{e9} \u{2713}\x1b[201~\r".as_bytes());
        // Embedded paste markers are stripped, nested ones too.
        assert_eq!(keys(plain, 3, &Answer::Text("a\x1b[201~b\x1b[200~c")).unwrap(), b"4\x1b[200~abc\x1b[201~\r");
        assert_eq!(keys(plain, 3, &Answer::Text("a\x1b[20\x1b[201~1~b")).unwrap(), b"4\x1b[200~ab\x1b[201~\r");
        assert_eq!(keys(plain, 3, &Answer::Text("a\u{9b}201~b")).unwrap(), b"4\x1b[200~ab\x1b[201~\r");
        let long = "x".repeat(TEXT_MAX);
        assert_eq!(keys(plain, 3, &Answer::Text(&long)).unwrap().len(), 1 + 6 + TEXT_MAX + 6 + 1);
    }

    /// Every key is encoded for the kitty keyboard flags the application set: under the flags
    /// agy sets (5: disambiguate, alternate keys) a digit and Enter are their plain bytes and
    /// Escape is `CSI 27 u`; under "report all keys as escape codes" (8) each is a `CSI u`.
    #[test]
    fn keys_exact_bytes_under_kitty_flags() {
        let agy = InputModes { kitty: 5, bracketed_paste: true, ..InputModes::default() };
        assert_eq!(keys(agy, 3, &Answer::Option(2)).unwrap(), b"2");
        assert_eq!(keys(agy, 11, &Answer::Option(9)).unwrap(), b"9");
        assert_eq!(keys(agy, 3, &Answer::Skip).unwrap(), b"\x1b[27u");
        assert_eq!(keys(agy, 3, &Answer::Text("hi")).unwrap(), b"4\x1b[200~hi\x1b[201~\r");
        let all = InputModes { kitty: 8, ..agy };
        assert_eq!(keys(all, 3, &Answer::Option(2)).unwrap(), b"\x1b[50u");
        assert_eq!(keys(all, 11, &Answer::Option(9)).unwrap(), b"\x1b[57u");
        assert_eq!(keys(all, 3, &Answer::Skip).unwrap(), b"\x1b[27u");
        assert_eq!(keys(all, 3, &Answer::Text("hi")).unwrap(), b"\x1b[52u\x1b[200~hi\x1b[201~\x1b[13u");
        assert_eq!(keys(InputModes { kitty: 13, ..agy }, 3, &Answer::Option(1)).unwrap(), b"\x1b[49u");
    }

    #[test]
    fn keys_refusals() {
        let m = InputModes { bracketed_paste: true, ..InputModes::default() };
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
        // A Write-in without bracketed paste: the text would be typed key by key, which was
        // never checked against agy.
        for kitty in [0, 5, 8] {
            let off = InputModes { kitty, ..InputModes::default() };
            assert!(keys(off, 3, &Answer::Text("hi")).is_err(), "kitty {kitty}");
            assert!(keys(off, 3, &Answer::Option(1)).is_ok(), "kitty {kitty}");
        }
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
        // The heading must start its line at the first column, and the list footer must be
        // below it. `esc Skip` alone is not the footer: a narrow pane cuts it off.
        let nav = "  \u{2191}/\u{2193} Navigate \u{b7} enter Select \u{b7} esc Skip";
        assert!(showing(&screen(&["Question 1/1: Which?", "> 1. A", nav])));
        assert!(!showing(&screen(&["  I asked: Question 1/1: Which?", nav])));
        assert!(!showing(&screen(&["  Question 1/1: Which?", "> 1. A", nav])));
        assert!(!showing(&screen(&["Question 1/1: Which?", "> 1. A"])));
        assert!(!showing(&screen(&["Question 1/1: Which?", "> 1. A", "  esc Skip"])));
        assert!(!showing(&screen(&[nav, "Question 1/1: Which?", "> 1. A"])));
        assert!(!showing(&screen(&[nav])));
        assert!(!showing(&screen(&["  esc Skip"])));
        assert!(!showing(&screen(&[])));
        assert!(!showing(&screen(&["", "   ", ""])));
    }

    fn fixture(text: &str) -> Vec<String> {
        text.lines().map(str::to_string).collect()
    }

    fn at(index: usize, count: usize, boxes: Boxes) -> Option<Page> {
        Some(Page { index, count, boxes })
    }

    /// agy 1.5.27 asking two questions (a single-select with 3 options, then a multi-select
    /// with 4), as clothod's vt read each page in a hand run at 80 columns.
    #[test]
    fn page_over_the_captured_screens() {
        macro_rules! shot {
            ($name:literal) => {
                fixture(include_str!(concat!("../tests/fixtures/antigravity/screens/", $name, ".txt")))
            };
        }
        assert_eq!(page(&shot!("user-q1-list"), 3), at(1, 2, Boxes::None));
        // Back from the Write-in field with Escape: the list again.
        assert_eq!(page(&shot!("user-q1-list-back-from-writein"), 3), at(1, 2, Boxes::None));
        // Back on an answered question with the left arrow: its pick has a tick, not a box.
        assert_eq!(page(&shot!("user-q1-answered"), 3), at(1, 2, Boxes::None));
        assert_eq!(page(&shot!("user-q1-writein"), 3), None);
        assert_eq!(page(&shot!("user-q2-multi-list"), 4), at(2, 2, Boxes::Clear));
        assert_eq!(page(&shot!("user-q2-multi-list-again"), 4), at(2, 2, Boxes::Clear));
        assert_eq!(page(&shot!("user-q2-multi-none-checked-highlight-2"), 4), at(2, 2, Boxes::Clear));
        assert_eq!(page(&shot!("user-q2-multi-one-checked"), 4), at(2, 2, Boxes::Checked));
        assert_eq!(page(&shot!("user-q2-multi-back-from-writein"), 4), at(2, 2, Boxes::Checked));
        assert_eq!(page(&shot!("user-q2-multi-writein"), 4), None);
        assert_eq!(page(&shot!("user-done"), 4), None);
        // A later hand run, answered through `agent.answer`: the last question as a
        // single-select, a multi-select in the middle, and both pages in a 48-column pane, where
        // the footer loses its end.
        assert_eq!(page(&shot!("two-q2-last-single-list"), 2), at(2, 2, Boxes::None));
        assert_eq!(page(&shot!("three-q2-middle-multi-list"), 3), at(2, 3, Boxes::Clear));
        assert_eq!(page(&shot!("narrow-q1-list"), 3), at(1, 2, Boxes::None));
        assert_eq!(page(&shot!("narrow-q2-multi-list"), 4), at(2, 2, Boxes::Clear));
        assert!(shot!("narrow-q1-list").iter().all(|l| l.chars().count() <= 48 && !l.contains("esc Skip")));
        assert_eq!(page(&shot!("user-q2-multi-list"), 5), at(2, 2, Boxes::Unclear));
        assert_eq!(page(&shot!("user-q2-multi-list"), 3), at(2, 2, Boxes::Unclear));
        assert_eq!(page(&shot!("user-q2-multi-list"), 0), at(2, 2, Boxes::Unclear));
        assert_eq!(page(&shot!("user-q2-multi-one-checked"), 9), at(2, 2, Boxes::Checked));
        // The legacy check is for a call's only question.
        assert!(!showing(&shot!("user-q1-list")));
        assert!(!showing(&shot!("user-q2-multi-list")));
    }

    /// The highlight on the Write-in line (moved there with the arrow keys, nothing checked):
    /// the footer reads `enter Write-in`, and the page is still one whose digits act on their
    /// own lines. Seen from agy 1.5.27 in a hand run at 80 columns:
    ///
    /// - a multi-select (`Question 1/1`), highlight on Write-in, sent `24` and Enter as one
    ///   write: agy reported `A1: Swift, Python`. The same through `agent.answer {index: 1,
    ///   options: [3, 1]}`: `A1: Rust, Go`. And on the last of two questions, `13` and Enter:
    ///   `A2: Rust, Go`;
    /// - the digit `2` alone from there: the box of line 2 checked, the highlight on line 2,
    ///   the footer `enter Submit` again (`multi-digit-2-from-writein-highlight`);
    /// - a single-select (`Question 1/2`), highlight on Write-in, the digit `2`: `A1: Light`,
    ///   and the picker on question 2 at once.
    ///
    /// So `options` is offered on such a page like on any other with empty boxes.
    #[test]
    fn page_with_the_highlight_on_write_in() {
        macro_rules! shot {
            ($name:literal) => {
                fixture(include_str!(concat!("../tests/fixtures/antigravity/screens/", $name, ".txt")))
            };
        }
        let on_write_in = |s: &[String], line: usize| s.iter().any(|l| *l == format!("> {line}. Write-in...")) && s.iter().any(|l| l.contains("enter Write-in"));
        let multi = shot!("multi-writein-highlight-none-checked");
        assert!(on_write_in(&multi, 5));
        assert_eq!(page(&multi, 4), at(1, 1, Boxes::Clear));
        assert_eq!(step_ways(4, true, page(&multi, 4).unwrap().boxes), ["options", "skip"]);
        let last = shot!("user-q2-multi-writein-highlight-none-checked");
        assert!(on_write_in(&last, 5));
        assert_eq!(page(&last, 4), at(2, 2, Boxes::Clear));
        // One digit from there: its box is checked and the highlight is on its line.
        let toggled = shot!("multi-digit-2-from-writein-highlight");
        assert!(!on_write_in(&toggled, 5) && toggled.iter().any(|l| l == "> 2. [x] Swift") && toggled.iter().any(|l| l.contains("enter Submit")));
        assert_eq!(page(&toggled, 4), at(1, 1, Boxes::Checked));
        let single = shot!("single-q1-writein-highlight");
        assert!(on_write_in(&single, 4));
        assert_eq!(page(&single, 3), at(1, 2, Boxes::None));
        assert_eq!(step_ways(3, false, page(&single, 3).unwrap().boxes), ["option", "text", "skip"]);
    }

    /// Every list footer seen from agy 1.5.27: in the captured screens and in the hand run
    /// behind `showing_is_the_list_page_only`. Only its start is read.
    #[test]
    fn page_by_footer() {
        let footers = [
            // A call's only question: single-select, the highlight on Write-in, multi-select.
            "  \u{2191}/\u{2193} Navigate \u{b7} enter Select \u{b7} esc Skip",
            "  \u{2191}/\u{2193} Navigate \u{b7} enter Write-in \u{b7} esc Skip",
            "  \u{2191}/\u{2193} Navigate \u{b7} space Toggle \u{b7} enter Submit \u{b7} esc Skip",
            // The first of several, and with the highlight on Write-in.
            "  \u{2191}/\u{2193} Navigate \u{b7} \u{2192} Next \u{b7} enter Select \u{b7} esc Skip",
            "  \u{2191}/\u{2193} Navigate \u{b7} \u{2192} Next \u{b7} enter Write-in \u{b7} esc Skip",
            // A middle one.
            "  \u{2191}/\u{2193} Navigate \u{b7} \u{2190} Back \u{b7} \u{2192} Next \u{b7} enter Select \u{b7} esc Skip",
            // A middle multi-select.
            "  \u{2191}/\u{2193} Navigate \u{b7} \u{2190} Back \u{b7} \u{2192} Next \u{b7} space Toggle \u{b7} enter Submit \u{b7} esc Skip",
            // The last, a single-select.
            "  \u{2191}/\u{2193} Navigate \u{b7} \u{2190} Back \u{b7} enter Submit All \u{b7} esc Skip",
            // The last, a multi-select, and with the highlight on Write-in.
            "  \u{2191}/\u{2193} Navigate \u{b7} \u{2190} Back \u{b7} space Toggle \u{b7} enter Submit All \u{b7} esc Skip",
            "  \u{2191}/\u{2193} Navigate \u{b7} \u{2190} Back \u{b7} space Toggle \u{b7} enter Write-in \u{b7} esc Skip",
        ];
        for footer in footers {
            let s = screen(&["Question 2/3: Which license?", "", "> 1. MIT", "  2. Apache-2.0", "  3. Write-in...", "", footer, "esc to cancel"]);
            assert_eq!(page(&s, 2), at(2, 3, Boxes::None), "{footer}");
            // Cut anywhere after its start, as a narrow pane cuts it.
            for cols in [14, 20, 30, 48, 60] {
                let cut: Vec<String> = s.iter().map(|l| l.chars().take(cols).collect()).collect();
                assert_eq!(page(&cut, 2), at(2, 3, Boxes::None), "{footer} at {cols}");
            }
            // Cut into its start, it proves nothing.
            let cut: Vec<String> = s.iter().map(|l| l.chars().take(13).collect()).collect();
            assert_eq!(page(&cut, 2), None, "{footer}");
        }
        // The Write-in field's footers, of a question that isn't the last and of the last.
        for footer in ["  enter Submit \u{b7} esc Back", "  enter Submit All \u{b7} esc Back", "  enter Submit All \u{b7} es", "  enter Submit"] {
            let s = screen(&["Question 2/3: Which license?", "", "  1. MIT", "> 2. Write-in...", "", "  Your answer:", "", footer]);
            assert_eq!(page(&s, 1), None, "{footer}");
            // Even next to a list footer.
            let s = screen(&["Question 2/3: Which license?", "", "  1. MIT", "> 2. Write-in...", "", footers[0], footer]);
            assert_eq!(page(&s, 1), None, "{footer}");
        }
        let s = screen(&["Question 2/3: Which license?", "", "  1. MIT", "> 2. Write-in...", "", "  Your answer:", "", footers[0]]);
        assert_eq!(page(&s, 1), None);
    }

    /// A 48-column pane: the footers lose their ends (`esc Skip` and more) and the heading
    /// wraps. The list page is still recognised, and the Write-in field still refused.
    #[test]
    fn page_in_a_narrow_pane() {
        let single = "  \u{2191}/\u{2193} Navigate \u{b7} \u{2192} Next \u{b7} enter Select \u{b7} esc Ski";
        let multi = "  \u{2191}/\u{2193} Navigate \u{b7} \u{2190} Back \u{b7} space Toggle \u{b7} enter S";
        assert_eq!((single.chars().count(), multi.chars().count()), (48, 48));
        let list = screen(&[
            "? Which database should the notes app use?",
            "",
            "Question",
            "\u{2500}".repeat(48).as_str(),
            "",
            "Question 1/2: Which database should the notes ap",
            "p use?",
            "",
            "> 1. (Recommended) SQLite",
            "  2. PostgreSQL",
            "  3. Write-in...",
            "",
            single,
            "esc to cancel               Gemini 3.1 Pro \u{b7} low",
        ]);
        assert!(list.iter().all(|l| l.chars().count() <= 48));
        assert_eq!(page(&list, 2), at(1, 2, Boxes::None));
        let boxes = screen(&[
            "Question 2/4: Which checks should run before a",
            "merge?",
            "",
            "> 1. [ ] Unit tests",
            "  2. [ ] Lint",
            "  3. [ ] End-to-end tests",
            "  4. Write-in...",
            "",
            multi,
        ]);
        assert_eq!(page(&boxes, 3), at(2, 4, Boxes::Clear));
        let write_in = screen(&["Question 2/4: Which checks should run before a", "merge?", "", "  1. [ ] Unit tests", "> 2. Write-in...", "", "  Your answer:", "", "", "  enter Submit \u{b7} esc Back"]);
        assert_eq!(page(&write_in, 1), None);
    }

    #[test]
    fn page_needs_one_heading_at_the_first_column() {
        let nav = "  \u{2191}/\u{2193} Navigate \u{b7} \u{2190} Back \u{b7} enter Select \u{b7} esc Skip";
        let with = |heading: &[&str]| {
            let mut s = screen(heading);
            s.extend(screen(&["", "> 1. A", "  2. B", "  3. Write-in...", "", nav]));
            s
        };
        assert_eq!(page(&with(&["Question 2/2: x"]), 2), at(2, 2, Boxes::None));
        assert_eq!(page(&with(&["Question 12/12: x"]), 2), at(12, 12, Boxes::None));
        assert_eq!(page(&with(&["Question 2/2:"]), 2), at(2, 2, Boxes::None));
        // A Write-in answer the picker draws on its line, and an indented heading.
        assert_eq!(page(&with(&["> 4. \u{2713} Question 2/2: x"]), 2), None);
        assert_eq!(page(&with(&["  Question 1/2: x"]), 2), None);
        assert_eq!(page(&with(&[" Question 1/2: x"]), 2), None);
        // Next to the real heading they don't count either way.
        assert_eq!(page(&with(&["Question 1/2: Which?", "", "  1. A", "> 4. \u{2713} Question 2/2: x"]), 2), at(1, 2, Boxes::None));
        assert_eq!(page(&with(&["  Question 2/2: quoted", "Question 1/2: Which?"]), 2), at(1, 2, Boxes::None));
        // Two headings: which page is it?
        assert_eq!(page(&with(&["Question 1/2: Which?", "Question 2/2: And?"]), 2), None);
        assert_eq!(page(&with(&["Question 1/2: Which?", "Question 1/2: Which?"]), 2), None);
        // Not a heading.
        for bad in ["Question 0/2: x", "Question 3/2: x", "Question 0/0: x", "Question 1/2 x", "Question 1: x", "Question a/2: x", "Question 1/b: x", "Question +1/2: x", "Question 1 /2: x", "Question /2: x", "Question 1/: x", "Question", "question 1/2: x", "Questions 1/2: x", "Question 99999999999999999999999/99999999999999999999999: x"] {
            assert_eq!(page(&with(&[bad]), 2), None, "{bad}");
        }
        // The footer above the heading is some other page's.
        let mut above = screen(&[nav]);
        above.extend(screen(&["Question 1/2: Which?", "", "> 1. A"]));
        assert_eq!(page(&above, 1), None);
    }

    #[test]
    fn page_reads_the_boxes() {
        let nav = "  \u{2191}/\u{2193} Navigate \u{b7} space Toggle \u{b7} enter Submit \u{b7} esc Skip";
        let with = |lines: &[&str]| {
            let mut s = screen(&["Question 1/1: Which checks?", ""]);
            s.extend(screen(lines));
            s.extend(screen(&["", nav]));
            s
        };
        let boxes = |lines: &[&str], options: usize| page(&with(lines), options).unwrap().boxes;
        assert_eq!(boxes(&["> 1. [ ] A", "  2. [ ] B", "  3. [ ] C", "  4. Write-in..."], 3), Boxes::Clear);
        assert_eq!(boxes(&["  1. [ ] A", "  2. [ ] B", "> 3. [ ] C", "  4. Write-in..."], 3), Boxes::Clear);
        assert_eq!(boxes(&["> 1. [ ] A", "  2. Write-in..."], 1), Boxes::Clear);
        assert_eq!(boxes(&["> 1. [ ] A", "  2. [x] B", "  3. [ ] C", "  4. Write-in..."], 3), Boxes::Checked);
        assert_eq!(boxes(&["> 1. [x] A", "  2. [x] B", "  3. [x] C", "  4. Write-in..."], 3), Boxes::Checked);
        // No boxes: a single-select page.
        assert_eq!(boxes(&["> 1. A", "  2. B", "  3. Write-in..."], 2), Boxes::None);
        // A box later in a label is the label's own text.
        assert_eq!(boxes(&["> 1. [ ] Mark it [x] done", "  2. [ ] B"], 2), Boxes::Clear);
        assert_eq!(boxes(&["> 1. Mark it [x] done", "  2. B [ ] C"], 2), Boxes::None);
        // An option line off screen (the list scrolled), at either end.
        assert_eq!(boxes(&["> 2. [ ] B", "  3. [ ] C", "  4. Write-in..."], 3), Boxes::Unclear);
        assert_eq!(boxes(&["> 1. [ ] A", "  2. [ ] B"], 3), Boxes::Unclear);
        // But a checked box seen is checked, whatever else is missing.
        assert_eq!(boxes(&["> 2. [x] B", "  3. [ ] C"], 3), Boxes::Checked);
        // A line twice, a line past the question's options, a question with none.
        assert_eq!(boxes(&["> 1. [ ] A", "  1. [ ] A", "  2. [ ] B"], 2), Boxes::Unclear);
        assert_eq!(boxes(&["> 1. [ ] A", "  2. [ ] B", "  3. [ ] C"], 2), Boxes::Unclear);
        assert_eq!(boxes(&["> 1. [ ] A"], 0), Boxes::Unclear);
        // Only lines below the heading are read, and only in the picker's own shape.
        let mut s = screen(&["  1. [x] an earlier list", "  1. [ ] A"]);
        s.extend(with(&["> 1. [ ] A", "  2. [ ] B"]));
        assert_eq!(page(&s, 2).unwrap().boxes, Boxes::Clear);
        assert_eq!(boxes(&["1. [ ] A", "    2. [ ] B", "- [ ] C", "  a. [ ] D", "  3.[ ] E", "  4. [X] F", "  5. [] G", "  6. [ ]H"], 2), Boxes::None);
        // A label cut down to nothing still has its box.
        assert_eq!(boxes(&["> 1. [ ]", "  2. [x]"], 2), Boxes::Checked);
    }

    #[test]
    fn step_ways_by_page() {
        // Single-select, as `ways` has it for a call's only question.
        assert_eq!(step_ways(3, false, Boxes::None), ["option", "text", "skip"]);
        assert_eq!(step_ways(8, false, Boxes::None), ["option", "text", "skip"]);
        assert_eq!(step_ways(9, false, Boxes::None), ["option", "skip"]);
        assert_eq!(step_ways(11, false, Boxes::None), ["option", "skip"]);
        assert_eq!(step_ways(0, false, Boxes::None), ["text", "skip"]);
        for options in [0, 3, 9] {
            assert_eq!(step_ways(options, false, Boxes::None), ways(1, options, false));
            // A page with boxes is not the single-select the question described.
            for boxes in [Boxes::Clear, Boxes::Checked, Boxes::Unclear] {
                assert!(step_ways(options, false, boxes).is_empty(), "{options} {boxes:?}");
            }
        }
        // Multi-select: never a Write-in, and options only from a clear start.
        for options in [1, 4, 8, 9, 11] {
            assert_eq!(step_ways(options, true, Boxes::Clear), ["options", "skip"]);
            assert_eq!(step_ways(options, true, Boxes::Checked), ["skip"]);
            assert_eq!(step_ways(options, true, Boxes::Unclear), ["skip"]);
            assert!(step_ways(options, true, Boxes::None).is_empty());
        }
    }

    /// A multi-select answer is its digits in ascending order, then Enter, as one run of bytes
    /// whatever the order asked for. Bracketed paste has no part in it.
    #[test]
    fn keys_exact_bytes_for_options() {
        for bracketed_paste in [true, false] {
            let m = |kitty| InputModes { kitty, bracketed_paste, ..InputModes::default() };
            for kitty in [0, 5] {
                assert_eq!(keys(m(kitty), 4, &Answer::Options(&[2, 4])).unwrap(), b"24\r", "kitty {kitty}");
                assert_eq!(keys(m(kitty), 4, &Answer::Options(&[4, 2])).unwrap(), b"24\r", "kitty {kitty}");
                assert_eq!(keys(m(kitty), 4, &Answer::Options(&[1, 3])).unwrap(), b"13\r", "kitty {kitty}");
                assert_eq!(keys(m(kitty), 4, &Answer::Options(&[3])).unwrap(), b"3\r", "kitty {kitty}");
                assert_eq!(keys(m(kitty), 11, &Answer::Options(&[9, 1, 5])).unwrap(), b"159\r", "kitty {kitty}");
                assert_eq!(keys(m(kitty), 9, &Answer::Options(&[9, 8, 7, 6, 5, 4, 3, 2, 1])).unwrap(), b"123456789\r", "kitty {kitty}");
            }
            assert_eq!(keys(m(8), 4, &Answer::Options(&[2, 4])).unwrap(), b"\x1b[50u\x1b[52u\x1b[13u");
            assert_eq!(keys(m(8), 4, &Answer::Options(&[4, 2])).unwrap(), b"\x1b[50u\x1b[52u\x1b[13u");
            assert_eq!(keys(m(8), 4, &Answer::Options(&[1, 3])).unwrap(), b"\x1b[49u\x1b[51u\x1b[13u");
            assert_eq!(keys(m(8), 4, &Answer::Options(&[3])).unwrap(), b"\x1b[51u\x1b[13u");
        }
    }

    #[test]
    fn keys_refusals_for_options() {
        for kitty in [0, 5, 8] {
            let m = InputModes { kitty, bracketed_paste: true, ..InputModes::default() };
            assert_eq!(keys(m, 4, &Answer::Options(&[])), Err("pick at least one option, or skip"));
            assert!(keys(m, 4, &Answer::Options(&[0])).is_err());
            assert!(keys(m, 4, &Answer::Options(&[1, 0])).is_err());
            assert!(keys(m, 4, &Answer::Options(&[5])).is_err());
            assert!(keys(m, 4, &Answer::Options(&[1, 5])).is_err());
            assert!(keys(m, 0, &Answer::Options(&[1])).is_err());
            assert!(keys(m, 11, &Answer::Options(&[10])).is_err());
            assert!(keys(m, 11, &Answer::Options(&[1, 10])).is_err());
            assert!(keys(m, 4, &Answer::Options(&[2, 2])).is_err());
            assert!(keys(m, 4, &Answer::Options(&[2, 4, 2])).is_err());
            assert!(keys(m, 4, &Answer::Options(&[usize::MAX])).is_err());
        }
    }
}
