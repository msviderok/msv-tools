use std::collections::{BTreeMap, HashMap};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Project {
    pub target: String,
    pub name: String,
    pub path: Option<String>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum NewThread {
    Matched {
        project: Project,
        prompt: String,
    },
    MissingPrompt {
        project: Project,
        spoken_error: String,
    },
    NoMatch {
        spoken: String,
        spoken_error: String,
    },
    Ambiguous {
        spoken: String,
        candidates: Vec<Project>,
        spoken_error: String,
    },
    NotCommand,
}

impl NewThread {
    pub fn spoken_error(&self) -> Option<&str> {
        match self {
            Self::MissingPrompt { spoken_error, .. }
            | Self::NoMatch { spoken_error, .. }
            | Self::Ambiguous { spoken_error, .. } => Some(spoken_error),
            _ => None,
        }
    }
}

/// Intent extraction is separate from project resolution so another extractor can supply
/// the project and prompt text without bypassing matching or ambiguity checks.
pub struct NewThreadIntent<'a> {
    pub project_and_prompt: &'a str,
}

impl<'a> NewThreadIntent<'a> {
    pub fn parse(transcript: &'a str) -> Option<Self> {
        let mut words = tokens(transcript).peekable();
        let first = words.next()?.word;
        if matches!(first.as_str(), "start" | "open" | "create") {
            for optional in ["a", "new"] {
                if words.peek().is_some_and(|word| word.word == optional) {
                    words.next();
                }
            }
        } else if first != "new" {
            return None;
        }
        let thread_word = words.next()?;
        if !matches!(thread_word.word.as_str(), "thread" | "threat") {
            return None;
        }
        let tail_start = if let Some(direction_end) = words
            .peek()
            .filter(|word| {
                matches!(
                    word.word.as_str(),
                    "in" | "for" | "on" | "at" | "under" | "inside"
                )
            })
            .map(|word| word.end)
        {
            words.next();
            direction_end
        } else {
            words.peek()?;
            thread_word.end
        };
        Some(Self {
            project_and_prompt: trim_separator(&transcript[tail_start..]),
        })
    }

    pub fn resolve(self, projects: &[Project], aliases: &HashMap<String, String>) -> NewThread {
        let tail = self.project_and_prompt;
        let words: Vec<_> = tokens(tail).collect();
        let mut best = None;
        let mut matches = BTreeMap::new();
        let mut consider = |label: &str, project: &Project| {
            let label = normalized(label);
            let count = label.len();
            if count == 0 || count > words.len() {
                return;
            }
            let spoken: Vec<_> = words[..count]
                .iter()
                .map(|token| token.word.as_str())
                .collect();
            let exact = label == spoken;
            if !exact && !one_typo(&label, &spoken) {
                return;
            }
            // Prefer exact matches, then the longest name at that confidence.
            let rank = (exact, count);
            if best.is_some_and(|old| rank < old) {
                return;
            }
            if best != Some(rank) {
                matches.clear();
                best = Some(rank);
            }
            matches.insert(project.target.clone(), project.clone());
        };

        for project in projects {
            for label in labels(project) {
                consider(label, project);
            }
        }
        for (alias, target) in aliases {
            let target = target.trim();
            if target.is_empty() {
                continue;
            }
            let mut resolved: Vec<_> = projects
                .iter()
                .filter(|project| {
                    project.target == target || project.path.as_deref() == Some(target)
                })
                .collect();
            if resolved.is_empty() {
                let name = normalized(target);
                resolved.extend(
                    projects
                        .iter()
                        .filter(|project| labels(project).any(|label| normalized(label) == name)),
                );
            }
            if resolved.is_empty() {
                consider(
                    alias,
                    &Project {
                        target: target.into(),
                        name: alias.clone(),
                        path: None,
                    },
                );
            } else {
                for project in resolved {
                    consider(alias, project);
                }
            }
        }

        let Some((_, count)) = best else {
            let spoken = tail
                .split([',', ':', '\n', '—'])
                .next()
                .unwrap_or("")
                .trim();
            let spoken = if spoken.is_empty() { "name" } else { spoken };
            return NewThread::NoMatch {
                spoken: spoken.into(),
                spoken_error: format!("Couldn't find project {spoken}. Transcript kept."),
            };
        };
        let end = words[count - 1].end;
        let mut candidates: Vec<_> = matches.into_values().collect();
        if candidates.len() > 1 {
            candidates.sort_by(|a, b| a.name.cmp(&b.name).then(a.target.cmp(&b.target)));
            let spoken = &tail[..end];
            let labels = candidates
                .iter()
                .map(|project| {
                    if candidates
                        .iter()
                        .filter(|other| other.name == project.name)
                        .count()
                        > 1
                    {
                        project.path.as_deref().unwrap_or(&project.target)
                    } else {
                        &project.name
                    }
                })
                .collect::<Vec<_>>()
                .join(" or ");
            return NewThread::Ambiguous {
                spoken: spoken.into(),
                candidates,
                spoken_error: format!(
                    "Multiple projects match {spoken}: {labels}. Transcript kept."
                ),
            };
        }
        let project = candidates
            .pop()
            .expect("a match has at least one candidate");
        let remainder = match tail.chars().next() {
            Some('"') => tail[end..].strip_prefix('"').unwrap_or(&tail[end..]),
            Some('“') => tail[end..].strip_prefix('”').unwrap_or(&tail[end..]),
            _ => &tail[end..],
        };
        let prompt = trim_separator(remainder);
        if prompt.trim_matches(['.', '!', '?']).trim().is_empty() {
            NewThread::MissingPrompt {
                project,
                spoken_error: "Say a prompt after the project name to start a new thread.".into(),
            }
        } else {
            NewThread::Matched {
                project,
                prompt: prompt.into(),
            }
        }
    }
}

fn labels(project: &Project) -> impl Iterator<Item = &str> {
    let folder = project.path.as_deref().and_then(|path| {
        path.trim_end_matches(['/', '\\'])
            .rsplit(['/', '\\'])
            .next()
    });
    [
        Some(project.name.as_str()),
        Some(project.target.as_str()),
        project.path.as_deref(),
        folder,
    ]
    .into_iter()
    .flatten()
}

struct Token {
    word: String,
    end: usize,
}

fn tokens(text: &str) -> impl Iterator<Item = Token> + '_ {
    let mut chars = text.char_indices();
    std::iter::from_fn(move || {
        let (start, _) = chars.find(|(_, ch)| ch.is_alphanumeric())?;
        let end = chars
            .find(|(_, ch)| !ch.is_alphanumeric())
            .map_or(text.len(), |(index, _)| index);
        Some(Token {
            word: text[start..end].to_lowercase(),
            end,
        })
    })
}

fn normalized(text: &str) -> Vec<String> {
    tokens(text).map(|token| token.word).collect()
}

fn trim_separator(text: &str) -> &str {
    let text = text.trim();
    let text = text.trim_start_matches(|ch: char| {
        ch.is_whitespace() || matches!(ch, ',' | ':' | ';' | '–' | '—')
    });
    ["- ", ". "]
        .iter()
        .find_map(|separator| text.strip_prefix(separator))
        .map_or(text, str::trim_start)
}

// Allow a single edit (including a transposition) in one word, backed by at
// least six characters across the name. Other words must match exactly.
fn one_typo(expected: &[String], spoken: &[&str]) -> bool {
    if expected
        .iter()
        .map(|word| word.chars().count())
        .sum::<usize>()
        < 6
    {
        return false;
    }
    let mut differences = expected
        .iter()
        .zip(spoken)
        .filter(|(left, right)| left.as_str() != **right);
    let Some((left, right)) = differences.next() else {
        return false;
    };
    if differences.next().is_some() {
        return false;
    }
    let left: Vec<_> = left.chars().collect();
    let right: Vec<_> = right.chars().collect();
    if left.len().min(right.len()) < 4 || left.len().abs_diff(right.len()) > 1 {
        return false;
    }
    let prefix = left.iter().zip(&right).take_while(|(a, b)| a == b).count();
    let left = &left[prefix..];
    let right = &right[prefix..];
    match left.len().cmp(&right.len()) {
        std::cmp::Ordering::Less => left == &right[1..],
        std::cmp::Ordering::Greater => &left[1..] == right,
        std::cmp::Ordering::Equal => {
            left[1..] == right[1..]
                || (left.len() >= 2
                    && left[0] == right[1]
                    && left[1] == right[0]
                    && left[2..] == right[2..])
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn project(target: &str, name: &str, path: &str) -> Project {
        Project {
            target: target.into(),
            name: name.into(),
            path: Some(path.into()),
        }
    }

    fn resolve(text: &str, projects: &[Project], aliases: &HashMap<String, String>) -> NewThread {
        NewThreadIntent::parse(text).map_or(NewThread::NotCommand, |intent| {
            intent.resolve(projects, aliases)
        })
    }

    fn assert_match(
        text: &str,
        projects: &[Project],
        aliases: &HashMap<String, String>,
        target: &str,
        expected_prompt: &str,
    ) {
        let outcome = resolve(text, projects, aliases);
        assert!(
            matches!(&outcome, NewThread::Matched { project, prompt }
                if project.target == target && prompt == expected_prompt),
            "{text:?} resolved to {outcome:?}"
        );
    }

    #[test]
    fn accepts_each_anchored_pattern_and_optional_word() {
        let projects = [project("voice", "Voice Control", "/projects/voice-control")];
        let aliases = HashMap::new();
        for direction in ["in", "for", "on"] {
            assert_match(
                &format!("New thread {direction} voice control fix audio"),
                &projects,
                &aliases,
                "voice",
                "fix audio",
            );
            for verb in ["start", "open", "create"] {
                for modifier in ["", " a", " new", " a new"] {
                    assert_match(
                        &format!("{verb}{modifier} thread {direction} voice control fix audio"),
                        &projects,
                        &aliases,
                        "voice",
                        "fix audio",
                    );
                }
            }
        }
    }

    #[test]
    fn matches_the_longest_exact_prefix_and_preserves_the_prompt() {
        let projects = [
            project("short", "Voice", "/projects/voice"),
            project("long", "Dictation", "/projects/Voice_Control"),
        ];
        let aliases = HashMap::new();
        for name in [
            "Voice Control",
            "VOICE-CONTROL",
            "voice_control",
            "“Voice Control”",
            "/projects/Voice_Control",
        ] {
            assert_match(
                &format!(
                    "New thread in {name}: Fix the Audio bug, then run tests.\nKeep this line."
                ),
                &projects,
                &aliases,
                "long",
                "Fix the Audio bug, then run tests.\nKeep this line.",
            );
        }
        assert_match(
            "new thread in voice-control: --help is broken",
            &projects,
            &aliases,
            "long",
            "--help is broken",
        );
    }

    #[test]
    fn accepts_one_typo_with_enough_evidence_and_prefers_exact_matches() {
        let projects = [project(
            "proj-123",
            "Voice Control",
            "/projects/voice-control",
        )];
        let aliases = HashMap::new();
        for name in [
            "voiec control",
            "voice contrl",
            "voiice control",
            "voice controm",
        ] {
            assert_match(
                &format!("new thread in {name} fix audio"),
                &projects,
                &aliases,
                "proj-123",
                "fix audio",
            );
        }
        for name in ["voiez contrl", "voice contrap", "noise catalogue"] {
            assert!(matches!(
                resolve(
                    &format!("new thread in {name} fix audio"),
                    &projects,
                    &aliases
                ),
                NewThread::NoMatch { .. }
            ));
        }

        let projects = [
            projects[0].clone(),
            project("second", "Voice Contral", "/projects/contral"),
        ];
        assert_match(
            "new thread in voice contral fix audio",
            &projects,
            &aliases,
            "second",
            "fix audio",
        );
        assert!(matches!(
            resolve("new thread in voice contrel fix audio", &projects, &aliases),
            NewThread::Ambiguous { candidates, .. } if candidates.len() == 2
        ));
        assert!(matches!(
            resolve(
                "new thread in Beet fix lint",
                &[project("p", "Beat", "/beat")],
                &aliases
            ),
            NewThread::NoMatch { .. }
        ));
    }

    #[test]
    fn resolves_alias_targets_as_ids_titles_and_paths() {
        let projects = [project(
            "proj-123",
            "Dictation App",
            "/projects/voice-control",
        )];
        let aliases = HashMap::from([
            ("office voice".into(), "proj-123".into()),
            ("daily driver".into(), "DICTATION APP".into()),
            ("personal voice".into(), "/projects/voice-control".into()),
            ("fresh project".into(), "/projects/empty-folder".into()),
        ]);
        for alias in ["office voice", "daily driver", "personal voice"] {
            assert_match(
                &format!("Start a thread in {alias}, ship it"),
                &projects,
                &aliases,
                "proj-123",
                "ship it",
            );
        }
        assert_match(
            "new thread in fresh project ship it",
            &projects,
            &aliases,
            "/projects/empty-folder",
            "ship it",
        );
    }

    #[test]
    fn reports_missing_prompt_and_unknown_projects() {
        let projects = [project("voice", "Voice Control", "/projects/voice-control")];
        let aliases = HashMap::new();
        for text in [
            "new thread in voice control",
            "new thread in voice control.",
            "Open a new thread for Voice Control,",
        ] {
            let outcome = resolve(text, &projects, &aliases);
            assert!(
                matches!(&outcome, NewThread::MissingPrompt { project, .. } if project.target == "voice")
            );
            assert_eq!(
                outcome.spoken_error(),
                Some("Say a prompt after the project name to start a new thread.")
            );
        }
        assert_eq!(
            resolve(
                "new thread on unknown project, fix audio",
                &projects,
                &aliases
            ),
            NewThread::NoMatch {
                spoken: "unknown project".into(),
                spoken_error: "Couldn't find project unknown project. Transcript kept.".into(),
            }
        );
    }

    #[test]
    fn reports_distinct_projects_sharing_the_same_spoken_name() {
        let projects = [
            project("b", "Dictation", "/home/voice-control"),
            project("a", "Voice Control", "/work/voice-control"),
        ];
        let outcome = resolve(
            "new thread in Voice Control: check audio",
            &projects,
            &HashMap::new(),
        );
        assert_eq!(outcome, NewThread::Ambiguous {
            spoken: "Voice Control".into(),
            candidates: vec![projects[0].clone(), projects[1].clone()],
            spoken_error: "Multiple projects match Voice Control: Dictation or Voice Control. Transcript kept.".into(),
        });
    }

    #[test]
    fn accepts_optional_preposition_and_threat_homophone() {
        let projects = [project("p1", "voice-control", "/code/voice-control")];
        for text in [
            "new thread voice control fix the bug",
            "new threat voice control fix the bug",
            "new thread at voice control fix the bug",
            "start a new threat voice control fix the bug",
        ] {
            assert_eq!(
                resolve(text, &projects, &HashMap::new()),
                NewThread::Matched {
                    project: projects[0].clone(),
                    prompt: "fix the bug".into(),
                }
            );
        }
    }

    #[test]
    fn ignores_mid_sentence_and_incomplete_command_prefixes() {
        for text in [
            "Please open a new thread in voice control",
            "We should start a thread for voice control",
            "create a new thread",
            "new thread",
            "renew thread in voice control",
        ] {
            assert_eq!(resolve(text, &[], &HashMap::new()), NewThread::NotCommand);
        }
    }
}
