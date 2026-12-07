use regex::{Captures, Regex};
use std::sync::LazyLock;

const SOFT_CHAR_BUDGET: usize = 750;
const SOFT_WORD_BUDGET: usize = 130;
const MAX_LEAD_SENTENCES: usize = 2;
const MAX_BULLET_SENTENCES: usize = 5;

pub fn format_spoken_summary(thread_title: Option<&str>, markdown: &str, failed: bool) -> String {
    let mut summary = String::new();
    if thread_title.is_some() || failed {
        let title = thread_title
            .map(|title| clean_text(title, false))
            .unwrap_or_default();
        let title = title.trim_matches(|ch: char| {
            ch.is_whitespace() || matches!(ch, '#' | '.' | '!' | '?' | ':')
        });
        summary.push_str(if title.is_empty() { "Task" } else { title });
        summary.push_str(if failed { " failed." } else { " is done." });
    }

    let mut leads = 0;
    let mut bullets = 0;
    let mut chars = summary.chars().count();
    let mut words = summary.split_whitespace().count();
    for (bullet, block) in reply_blocks(markdown) {
        if (bullet && bullets == MAX_BULLET_SENTENCES)
            || (!bullet && (bullets > 0 || leads == MAX_LEAD_SENTENCES))
        {
            continue;
        }
        for sentence in sentences(&block) {
            let separator = usize::from(!summary.is_empty());
            let next_chars = chars + separator + sentence.chars().count();
            let next_words = words + sentence.split_whitespace().count();
            if leads + bullets > 0
                && (next_chars > SOFT_CHAR_BUDGET || next_words > SOFT_WORD_BUDGET)
            {
                break;
            }
            if separator > 0 {
                summary.push(' ');
            }
            summary.push_str(&sentence);
            chars = next_chars;
            words = next_words;
            if bullet {
                bullets += 1;
                break;
            }
            leads += 1;
            if leads == MAX_LEAD_SENTENCES {
                break;
            }
        }
    }

    if summary.is_empty() {
        "No details to read.".into()
    } else {
        summary
    }
}

fn reply_blocks(markdown: &str) -> Vec<(bool, String)> {
    static HEADING: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"^(#{1,6})\s+(.+?)\s*#*$").unwrap());
    static BULLET: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"^(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s+)?").unwrap());

    let mut blocks = Vec::new();
    let mut block = String::new();
    let mut bullet = false;
    let mut seen_bullet = false;
    let mut skip_item = false;
    let mut skip_section = None;
    let mut lines = prose_lines(markdown).into_iter().peekable();

    let flush = |blocks: &mut Vec<_>, block: &mut String, bullet| {
        if !block.is_empty() {
            blocks.push((bullet, std::mem::take(block)));
        }
    };

    while let Some(line) = lines.next() {
        let line = line.trim_start_matches('>').trim_start();
        let heading = HEADING.captures(line);
        let bullet_marker = BULLET.find(line);
        let unmarked = bullet_marker.map_or(line, |marker| &line[marker.end()..]);
        let setext = bullet_marker.is_none()
            && !line.is_empty()
            && lines.peek().is_some_and(|next| {
                !next.is_empty()
                    && (next.bytes().all(|ch| ch == b'=') || next.bytes().all(|ch| ch == b'-'))
            });
        let bold_label = line
            .trim_end_matches(':')
            .strip_prefix("**")
            .and_then(|text| text.strip_suffix("**"))
            .is_some_and(|text| text.ends_with(':') || line.ends_with(':'));
        if heading.is_some()
            || setext
            || (bullet_marker.is_none() && bold_label)
            || (bullet_marker.is_none() && is_noise_label(line))
        {
            flush(&mut blocks, &mut block, bullet);
            bullet = false;
            skip_item = false;
            let (level, label) = if let Some(heading) = heading.as_ref() {
                (heading[1].len(), &heading[2])
            } else if setext {
                let underline = lines.next().unwrap();
                (if underline.starts_with('=') { 1 } else { 2 }, line)
            } else {
                (1, line)
            };
            if skip_section.is_none_or(|skipped_level| level <= skipped_level) {
                skip_section = is_noise_label(label).then_some(level);
            }
            continue;
        }
        if line.is_empty()
            || bullet_marker.is_some()
            || line.chars().all(|ch| matches!(ch, '-' | '*' | '_' | ' '))
        {
            flush(&mut blocks, &mut block, bullet);
            bullet = bullet_marker.is_some();
            skip_item = false;
            if !bullet {
                continue;
            }
        }
        if skip_section.is_some() || skip_item || (!bullet && seen_bullet) {
            continue;
        }

        let cleaned = clean_text(unmarked, bullet);
        if is_noise_item(unmarked)
            || (bullet_marker.is_some() && is_noise_label(unmarked))
            || !cleaned.chars().any(char::is_alphanumeric)
        {
            skip_item = bullet_marker.is_some();
            continue;
        }
        seen_bullet |= bullet;
        if !block.is_empty() {
            block.push(' ');
        }
        block.push_str(&cleaned);
    }
    flush(&mut blocks, &mut block, bullet);
    blocks
}

fn is_noise_label(text: &str) -> bool {
    let plain = text.replace(['*', '_'], "");
    let label = plain
        .split([':', '—', '·'])
        .next()
        .unwrap_or_default()
        .trim();
    [
        "verification",
        "verified",
        "modified files",
        "files changed",
        "changed files",
        "tests",
        "test results",
        "testing",
        "checks",
        "clippy",
        "lint",
    ]
    .iter()
    .any(|noise| label.eq_ignore_ascii_case(noise))
}

fn is_noise_item(text: &str) -> bool {
    static COMMAND: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"^(?:\$\s*|(?:\./)?(?:cargo|npm|pnpm|bunx|npx|yarn|git|adb|xcodebuild|gradlew|pytest|uv|bash|sh|docker|kubectl|curl|cd|ls)\s+[-\w./]|(?:go|swift)\s+(?:test|build|run)\b|make\s+(?:test|build|install)\b)").unwrap()
    });
    static PATH_ONLY: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"^(?:[\w.~+-]+/)+[\w.~+-]+/?$").unwrap());
    let text = text.trim().trim_matches('`');
    COMMAND.is_match(text) || PATH_ONLY.is_match(text)
}

fn clean_text(text: &str, strip_parentheticals: bool) -> String {
    static INLINE_CODE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"`+([^`\n]+)`+").unwrap());
    static ARTIFACTS: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(concat!(
            r#"(?ix)(?:"#,
            r#"(?:https?://|www\.)[^\s<>"'`\[\]]+"#,
            r#"|(?:\b(?:[\w.~+-]+/){2,}|\b(?:src|crates|scripts|app|build|target)/|(?:^|[\s(<])(?:~|\.{1,2})?/|\b[A-Z]:\\)(?:[^\s<>"'`|,;!?()\[\]]+)"#,
            r#"|\b(?:[\w.~+-]+/)*[\w.-]+\.(?:rs|swift|kt|kts|java|ts|tsx|js|jsx|mjs|py|rb|sh|toml|json|md|plist|yml|yaml|xml|sql|css|html|go|c|h|cpp|hpp|txt|lock|log|so|apk|pdf)\b(?:(?::|\#L)\d+(?:[-:L]\d+)?)?"#,
            r#"|\b(?-i:Dockerfile|Makefile|Cargo\.lock|AGENTS\.md|README|VERSION)\b"#,
            r#"|\b[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\b|\b(?:[0-9a-f]{7,64})\b"#,
            r#")"#,
        )).unwrap()
    });
    static PARENS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\s*\([^()]*\)").unwrap());
    static EMPTY_PARENS: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\(\s*\)").unwrap());
    static EMPHASIS: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"\b__([^_]+)__\b|\b_([^_]+)_\b|~~([^~]+)~~").unwrap());
    const OMITTED: &str = "\u{E000}";
    static REFERENCE_SENTENCE: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"(?i)(^|[.!?]\s+)(?:see|commit)\s+\x{E000}\s*(?:[.!?]|$)").unwrap()
    });
    static OMITTED_REFERENCE: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"(?i)\b(?:in|from|at|see|commit)\s+\x{E000}(?:\s*\x{E000})*\s*([,.!?;:]|$)")
            .unwrap()
    });
    static SPACE_BEFORE_PUNCTUATION: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"\s+([,.!?;:])").unwrap());

    let text = strip_links(text);
    let text = INLINE_CODE.replace_all(&text, |captures: &Captures<'_>| {
        let code = &captures[1];
        if code.contains(['/', '\\']) || ARTIFACTS.is_match(code) || is_noise_item(code) {
            OMITTED.to_owned()
        } else {
            code.to_owned()
        }
    });
    let text = ARTIFACTS.replace_all(&text, |captures: &Captures<'_>| {
        let artifact = &captures[0];
        let rest = artifact.trim_end_matches(['.', ',', ';', ':', '!', '?', ')']);
        let prefix = artifact
            .chars()
            .next()
            .filter(|ch| ch.is_whitespace() || matches!(ch, '(' | '<'));
        format!(
            "{}{OMITTED}{}",
            prefix.map_or("", |ch| &artifact[..ch.len_utf8()]),
            &artifact[rest.len()..]
        )
    });
    let mut text = text.into_owned();
    if strip_parentheticals {
        while PARENS.is_match(&text) {
            text = PARENS.replace_all(&text, "").into_owned();
        }
    }
    let text = text.replace(['*', '`', '<', '>'], "");
    let text = EMPHASIS.replace_all(&text, "${1}${2}${3}");
    let text = REFERENCE_SENTENCE.replace_all(&text, "$1");
    let text = OMITTED_REFERENCE
        .replace_all(&text, "$1")
        .replace(OMITTED, " ");
    let text = EMPTY_PARENS.replace_all(&text, "");
    let text = text.split_whitespace().collect::<Vec<_>>().join(" ");
    SPACE_BEFORE_PUNCTUATION
        .replace_all(&text, "$1")
        .into_owned()
}

fn sentences(mut text: &str) -> impl Iterator<Item = String> + '_ {
    std::iter::from_fn(move || {
        loop {
            text = text.trim();
            if text.is_empty() {
                return None;
            }

            let end = text
                .match_indices(['.', '!', '?'])
                .find_map(|(index, punctuation)| {
                    let tail = &text[index + 1..];
                    let next = tail.trim_start_matches(['"', '\'', '”', '’', ']', ')']);
                    if !next.is_empty() && !next.starts_with(char::is_whitespace) {
                        return None;
                    }
                    if next.len() != tail.len() && next.trim_start().starts_with(char::is_lowercase)
                    {
                        return None;
                    }
                    if punctuation == "."
                        && text[..index].ends_with("..")
                        && next.trim_start().starts_with(char::is_lowercase)
                    {
                        return None;
                    }
                    if punctuation == "."
                        && !next.trim().is_empty()
                        && is_abbreviation(
                            text[..=index]
                                .split_whitespace()
                                .next_back()
                                .unwrap_or_default(),
                        )
                    {
                        return None;
                    }
                    Some(text.len() - next.len())
                })
                .unwrap_or(text.len());

            let (sentence, rest) = text.split_at(end);
            text = rest;
            let sentence = sentence.trim_end_matches([',', ';', ':', ' ']);
            if !sentence.chars().any(char::is_alphanumeric) {
                continue;
            }
            let inner = sentence.trim_end_matches(['"', '\'', '”', '’', ']', ')']);
            let closing = &sentence[inner.len()..];
            if inner.ends_with(['.', '!', '?']) {
                let end = inner.len() - 1;
                return Some(format!("{}{closing}{}", &inner[..end], &inner[end..]));
            }
            return Some(format!("{sentence}."));
        }
    })
}

fn is_abbreviation(word: &str) -> bool {
    let word = word.trim_start_matches(['"', '\'', '“', '‘', '(']);
    let stem = word.trim_end_matches('.');
    if stem.chars().count() == 1 && stem.starts_with(char::is_uppercase) {
        return true;
    }
    [
        "Dr.", "Mr.", "Mrs.", "Ms.", "Prof.", "St.", "vs.", "e.g.", "i.e.", "etc.", "a.m.", "p.m.",
        "U.S.", "U.K.",
    ]
    .iter()
    .any(|abbreviation| word.eq_ignore_ascii_case(abbreviation))
}

fn prose_lines(markdown: &str) -> Vec<&str> {
    let mut fence = None;
    let mut lines = Vec::new();
    for line in markdown.lines() {
        let content = line.trim().trim_start_matches('>').trim_start();
        if let Some(marker) = content.chars().next().filter(|ch| matches!(ch, '`' | '~')) {
            let length = content.chars().take_while(|ch| *ch == marker).count();
            match fence {
                Some((open, count))
                    if marker == open && length >= count && content[length..].trim().is_empty() =>
                {
                    fence = None;
                    continue;
                }
                None if length >= 3 => {
                    fence = Some((marker, length));
                    continue;
                }
                _ => {}
            }
        }
        if fence.is_none() {
            lines.push(line.trim());
        }
    }

    lines
}

fn strip_links(text: &str) -> std::borrow::Cow<'_, str> {
    static LINKS: LazyLock<Regex> =
        LazyLock::new(|| Regex::new(r"!?\[([^\]\n]+)\]\((?:[^()\n]|\([^()\n]*\))*\)").unwrap());
    LINKS.replace_all(text, "$1")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn combines_opening_prose_and_first_sentence_of_each_meaningful_bullet() {
        let markdown = concat!(
            "Audio now recovers after sleep. Recording resumes automatically. A third lead sentence.\n",
            "## Changes\n",
            "- **The microphone reconnects** after wake. Ignore this second sentence.\n",
            "2. The status indicator reflects the active device (internal detail):\n",
            "- [x] Existing shortcuts still work! A second sentence.\n",
            "- The settings screen remembers the last device\n",
            "- Muting works while reconnecting? Follow-up detail.\n",
            "- A sixth takeaway.\n",
            "\nTrailing boilerplate.",
        );
        assert_eq!(
            format_spoken_summary(Some("Audio recovery"), markdown, false),
            "Audio recovery is done. Audio now recovers after sleep. Recording resumes automatically. The microphone reconnects after wake. The status indicator reflects the active device. Existing shortcuts still work! The settings screen remembers the last device. Muting works while reconnecting?"
        );
    }

    #[test]
    fn strips_markdown_artifacts_and_verification_sections() {
        let markdown = concat!(
            "## Summary\n",
            "> **Updated** [the audio settings](https://example.com/a_(b)) in `/Users/dev/src/voice_store.swift`. ",
            "See <https://example.com/logs>.\n",
            "\n````swift\n```\nIgnore this code.\n````\n",
            "## Changes\n",
            "- The device list refreshes in PopoverView.swift (FooView.swift:42)\n",
            "- The reconnect prompt is clearer in docs/prompt.rs:17.\n",
            "- Stored the results at https://example.com/results.\n",
            "- `cargo test --workspace`\n",
            "  Ignore the command continuation.\n",
            "- /tmp/build/result.log\n",
            "- docs/patches\n",
            "- [Report.md](/tmp/Report.md)\n",
            "- Commit d34db33.\n",
            "- e891ca75-32d0-4edb-8379-7a424c35ba8b\n",
            "- **Verified:** The build passed.\n",
            "## Verification\n",
            "### Device checks\n",
            "- Ignore the nested checks.\n",
            "## Modified Files\n",
            "- Ignore modified files.\n",
            "## Files Changed\n",
            "- Ignore changed files.\n",
            "**Tests**\n",
            "- Ignore the test results.\n",
            "**Follow-up:**\n",
            "- USB devices reconnect too.\n",
        );
        assert_eq!(
            format_spoken_summary(None, markdown, false),
            "Updated the audio settings. The device list refreshes. The reconnect prompt is clearer. Stored the results. USB devices reconnect too."
        );
    }

    #[test]
    fn keeps_an_over_budget_first_lead_or_bullet_whole() {
        let long = format!("{}finishes here!", "résumé ".repeat(150));
        for markdown in [
            format!("{long} Another sentence.\n- A small bullet."),
            format!("- {long} Another sentence.\n- A small bullet."),
        ] {
            assert_eq!(
                format_spoken_summary(Some("Build"), &markdown, false),
                format!("Build is done. {long}")
            );
        }
    }

    #[test]
    fn takes_whole_bullets_that_fit_both_budgets() {
        let over_word_budget = format!("- {}ends here.", "a ".repeat(130));
        let over_char_budget = format!("- {} ends here.", "é".repeat(750));
        let markdown = format!(
            "This is the lead.\n{over_word_budget}\n- This fits.\n{over_char_budget}\n- This fits too."
        );
        assert_eq!(
            format_spoken_summary(None, &markdown, false),
            "This is the lead. This fits. This fits too."
        );
        let long_bullets =
            "- The audio restart remains automatic after a device disconnects unexpectedly.\n"
                .repeat(20);
        assert_eq!(
            format_spoken_summary(None, &long_bullets, false),
            "The audio restart remains automatic after a device disconnects unexpectedly. "
                .repeat(5)
                .trim_end()
        );
        let sentence = format!("{} done.", "é".repeat(240));
        let long_bullets = format!("- {sentence}\n").repeat(8);
        assert_eq!(
            format_spoken_summary(None, &long_bullets, false),
            format!("{sentence} {sentence} {sentence}")
        );
    }

    #[test]
    fn handles_abbreviations_decimals_and_closing_quotes() {
        let markdown = concat!(
            "- Dr. Lee increased the delay from 1.5 to 2.0 seconds. Secondary detail.\n",
            "- The display says “Ready.” A second sentence.\n",
            "- The prompt asks “Are you sure?” before deleting files. Ignore this.\n",
            "- The client, e.g. the Android app, retries automatically. Extra detail.",
        );
        assert_eq!(
            format_spoken_summary(None, markdown, false),
            "Dr. Lee increased the delay from 1.5 to 2.0 seconds. The display says “Ready”. The prompt asks “Are you sure?” before deleting files. The client, e.g. the Android app, retries automatically."
        );
    }

    #[test]
    fn adds_task_status_for_a_title_or_failure_and_ends_empty_output_cleanly() {
        for (title, failed, expected) in [
            (
                Some(" ## **Fix** [audio](https://example.com) "),
                false,
                "Fix audio is done. Build check.",
            ),
            (Some("Fix audio"), true, "Fix audio failed. Build check."),
            (Some("  "), false, "Task is done. Build check."),
            (None, true, "Task failed. Build check."),
            (None, false, "Build check."),
        ] {
            assert_eq!(
                format_spoken_summary(title, "Build check", failed),
                expected
            );
        }
        assert_eq!(
            format_spoken_summary(None, "```\ncode\n```", true),
            "Task failed."
        );
        assert_eq!(
            format_spoken_summary(Some("Fix audio"), " ", false),
            "Fix audio is done."
        );
        assert_eq!(
            format_spoken_summary(None, " ", false),
            "No details to read."
        );
    }

    #[test]
    fn preserves_meaningful_prose_and_words_around_removed_artifacts() {
        let markdown = concat!(
            "**Sign in**\n",
            "- Make the device and/or the app reconnect.\n",
            "- The prompt asks users to log in.\n",
            "- The device can pause... then resume. Extra detail.",
        );
        assert_eq!(
            format_spoken_summary(None, markdown, false),
            "Sign in. Make the device and/or the app reconnect. The prompt asks users to log in. The device can pause... then resume."
        );
    }
}
