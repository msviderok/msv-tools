use anyhow::{Context, Result};
use serde_json::Value;
use std::collections::{BTreeMap, HashMap};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::time::{Duration, Instant};
use voice_core::new_thread::{NewThread, NewThreadIntent, Project};
use voice_core::protocol::SendResponse;
pub use voice_core::protocol::{SendMode, T3Thread, ThreadDetail, ThreadMessage, ThreadStatus};

fn t3_cli_path() -> PathBuf {
    if let Ok(p) = std::env::var("T3CODE_CLI_PATH") {
        let pb = PathBuf::from(p);
        if pb.exists() {
            return pb;
        }
    }
    if let Some(home) = dirs::home_dir() {
        let bundled = home.join(".t3/bin/t3");
        if bundled.exists() {
            return bundled;
        }
    }
    PathBuf::from("t3")
}

/// List active T3 Code threads (newest first) via `t3 thread list --json`.
pub fn list_threads() -> Result<Vec<T3Thread>> {
    list_threads_for_project(None)
}

fn thread_rows(project: Option<&str>) -> Result<Vec<Value>> {
    let explicit = project.map(str::trim).filter(|p| !p.is_empty());
    match run_thread_list(explicit) {
        Ok(rows) => Ok(rows),
        Err(err) if explicit.is_none() => {
            let project_ids = recent_local_project_ids();
            if project_ids.is_empty() {
                return Err(err);
            }
            let mut merged = Vec::new();
            let mut seen = std::collections::HashSet::new();
            let mut any_ok = false;
            for project_id in project_ids {
                if let Ok(rows) = run_thread_list(Some(&project_id)) {
                    any_ok = true;
                    for row in rows {
                        let key = row
                            .get("threadId")
                            .or_else(|| row.get("id"))
                            .and_then(Value::as_str)
                            .map(str::to_owned);
                        if key.as_ref().is_none_or(|id| seen.insert(id.clone())) {
                            merged.push(row);
                        }
                    }
                }
            }
            if !any_ok {
                return Err(err);
            }
            merged.sort_by(|a, b| {
                fn ts(row: &Value) -> &str {
                    row.get("updatedAt")
                        .or_else(|| row.get("createdAt"))
                        .and_then(Value::as_str)
                        .unwrap_or("")
                }
                ts(b).cmp(ts(a))
            });
            Ok(merged)
        }
        Err(err) => Err(err),
    }
}

fn run_thread_list(project: Option<&str>) -> Result<Vec<Value>> {
    let mut command = Command::new(t3_cli_path());
    command.args(["thread", "list"]);
    if let Some(project) = project {
        command.args(["--project", project]);
    }
    let out = command
        .arg("--json")
        .output()
        .context("Failed to execute `t3 thread list --json`")?;

    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        anyhow::bail!("t3 thread list failed: {}", stderr.trim());
    }

    serde_json::from_slice(&out.stdout).context("Invalid JSON from `t3 thread list --json`")
}

pub fn list_threads_for_project(project: Option<&str>) -> Result<Vec<T3Thread>> {
    Ok(parse_threads(thread_rows(project)?, None))
}

pub fn list_threads_in_thread_project(thread_id: &str) -> Result<Vec<T3Thread>> {
    let project = project_for_thread(thread_id)?;
    Ok(parse_threads(thread_rows(Some(&project))?, Some(thread_id)))
}

fn parse_threads(items: Vec<Value>, selected: Option<&str>) -> Vec<T3Thread> {
    let mut threads = Vec::new();
    for item in items {
        let settled = item
            .get("settled")
            .and_then(Value::as_bool)
            .unwrap_or(false)
            || item.get("settledAt").is_some_and(|v| !v.is_null());
        let id = item
            .get("threadId")
            .or_else(|| item.get("id"))
            .and_then(|v| v.as_str())
            .unwrap_or_default()
            .to_string();
        if id.is_empty() || (settled && selected != Some(id.as_str())) {
            continue;
        }
        let title = item
            .get("title")
            .and_then(|v| v.as_str())
            .unwrap_or("Untitled thread")
            .to_string();
        let status = item
            .get("status")
            .and_then(|v| v.as_str())
            .unwrap_or("idle")
            .to_string();
        threads.push(T3Thread { id, title, status });
    }
    threads
}

pub fn show_thread(thread_id: &str, messages: usize) -> Result<ThreadDetail> {
    serde_json::from_value(thread_detail_json(thread_id, messages)?)
        .context("Invalid thread details from `t3 thread show`")
}

pub fn project_for_thread(thread_id: &str) -> Result<String> {
    let detail = thread_detail_json(thread_id, 1)?;
    project_field(&detail["thread"], "projectId")
        .map(str::to_owned)
        .context("T3 thread has no project ID")
}

fn thread_detail_json(thread_id: &str, messages: usize) -> Result<Value> {
    let out = Command::new(t3_cli_path())
        .args([
            "thread",
            "show",
            "--messages",
            &messages.to_string(),
            "--json",
            thread_id,
        ])
        .output()
        .context("Failed to execute `t3 thread show`")?;

    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        anyhow::bail!("t3 thread show failed: {}", stderr.trim());
    }

    serde_json::from_slice(&out.stdout).context("Invalid JSON from `t3 thread show`")
}

/// Send a prompt directly to a T3 Code thread via `t3 thread send <threadId> -`.
/// Zero clipboard, zero AppleScript, zero ephemeral agent token expiry.
pub fn send_message(thread_id: &str, message: &str, mode: SendMode) -> Result<String> {
    send(thread_id, message, false)?;
    Ok(format!("t3 CLI ({})", mode.as_str()))
}

pub fn send_mobile_message(
    thread_id: String,
    message: &str,
    mode: SendMode,
) -> Result<SendResponse> {
    // The thread CLI queues messages during active runs for both legacy modes.
    let output = match mode {
        SendMode::Auto | SendMode::Steer => send(&thread_id, message, true)?,
    };
    // An accepted send may be queued and have no run ID yet.
    Ok(mobile_send_response(thread_id, &output.stdout))
}

fn mobile_send_response(thread_id: String, output: &[u8]) -> SendResponse {
    let data: Value = serde_json::from_slice(output).unwrap_or(Value::Null);
    let run_id = data.get("runId").and_then(Value::as_str).map(str::to_owned);
    let status = data
        .get("delivery")
        .or_else(|| data.get("status"))
        .and_then(Value::as_str)
        .unwrap_or("accepted")
        .to_owned();
    SendResponse {
        thread_id,
        run_id,
        status,
    }
}

fn send(thread_id: &str, message: &str, json: bool) -> Result<Output> {
    let mut command = Command::new(t3_cli_path());
    command.args(["thread", "send"]);
    if json {
        command.arg("--json");
    }
    let mut child = command
        .args([thread_id, "-"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .context("Failed to spawn `t3 thread send`")?;

    if let Some(mut stdin) = child.stdin.take() {
        stdin.write_all(message.as_bytes())?;
    }

    let out = child.wait_with_output()?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        anyhow::bail!("t3 thread send failed: {}", stderr.trim());
    }

    Ok(out)
}

/// Open a new thread in a project with `--generate-title` and the prompt on stdin.
pub fn start_thread_in_project(project_id: &str, message: &str) -> Result<SendResponse> {
    anyhow::ensure!(
        !project_id.is_empty() && !project_id.starts_with('-'),
        "Invalid T3 project target"
    );
    let mut child = Command::new(t3_cli_path())
        .args([
            "thread",
            "start",
            "--generate-title",
            "--json",
            project_id,
            "-",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .context("Failed to spawn `t3 thread start`")?;

    if let Some(mut stdin) = child.stdin.take() {
        stdin.write_all(message.as_bytes())?;
    }

    let out = child.wait_with_output()?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        anyhow::bail!("t3 thread start failed: {}", stderr.trim());
    }

    let data: Value =
        serde_json::from_slice(&out.stdout).context("Invalid JSON from `t3 thread start`")?;
    let thread_id = data
        .get("threadId")
        .or_else(|| data.get("id"))
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty())
        .context("T3 thread start did not return a thread ID")?
        .to_owned();
    let run_id = data.get("runId").and_then(Value::as_str).map(str::to_owned);
    Ok(SendResponse {
        thread_id,
        run_id,
        status: "started".to_owned(),
    })
}

/// Discover project IDs from thread rows and supplement the project-scoped
/// CLI output with the local catalog's titles and workspace roots.
pub fn list_projects() -> Vec<Project> {
    let mut projects = BTreeMap::new();
    for row in thread_rows(None)
        .unwrap_or_default()
        .into_iter()
        .chain(local_project_rows())
    {
        let Some(id) = project_field(&row, "projectId") else {
            continue;
        };
        let project = projects.entry(id.to_owned()).or_insert_with(|| Project {
            target: id.to_owned(),
            name: id.to_owned(),
            path: None,
        });
        if let Some(name) = project_field(&row, "projectName") {
            project.name = name.to_owned();
        }
        if let Some(path) = project_field(&row, "projectPath") {
            project.path = Some(path.to_owned());
        }
    }
    projects.into_values().collect()
}

fn project_field<'a>(row: &'a Value, key: &str) -> Option<&'a str> {
    row.get(key)
        .and_then(Value::as_str)
        .filter(|value| !value.trim().is_empty())
}

fn local_project_rows() -> Vec<Value> {
    let Some(base) = std::env::var_os("T3CODE_HOME")
        .filter(|path| !path.is_empty())
        .map(PathBuf::from)
        .or_else(|| dirs::home_dir().map(|home| home.join(".t3")))
    else {
        return Vec::new();
    };
    // This CLI has no project list command. Read only the project projection,
    // including projects that do not have any threads yet.
    for name in ["statev2.sqlite", "state.sqlite"] {
        let database = base.join("userdata").join(name);
        if !database.is_file() {
            continue;
        }
        let result = Command::new("/usr/bin/sqlite3")
            .args(["-readonly", "-json", "-cmd", ".timeout 500"])
            .arg(database)
            .arg("SELECT project_id AS projectId, title AS projectName, workspace_root AS projectPath FROM projection_projects WHERE deleted_at IS NULL")
            .output();
        if let Ok(output) = result
            && output.status.success()
        {
            if output.stdout.is_empty() {
                return Vec::new();
            }
            if let Ok(rows) = serde_json::from_slice(&output.stdout) {
                return rows;
            }
        }
    }
    Vec::new()
}

fn recent_local_project_ids() -> Vec<String> {
    if let Some(base) = std::env::var_os("T3CODE_HOME")
        .filter(|path| !path.is_empty())
        .map(PathBuf::from)
        .or_else(|| dirs::home_dir().map(|home| home.join(".t3")))
    {
        for name in ["statev2.sqlite", "state.sqlite"] {
            let database = base.join("userdata").join(name);
            if !database.is_file() {
                continue;
            }
            let result = Command::new("/usr/bin/sqlite3")
                .args(["-readonly", "-json", "-cmd", ".timeout 500"])
                .arg(&database)
                .arg("SELECT project_id AS projectId FROM projection_threads WHERE deleted_at IS NULL AND archived_at IS NULL AND settled_at IS NULL GROUP BY project_id ORDER BY MAX(updated_at) DESC LIMIT 8")
                .output();
            if let Ok(output) = result
                && output.status.success()
                && !output.stdout.is_empty()
                && let Ok(rows) = serde_json::from_slice::<Vec<Value>>(&output.stdout)
            {
                let ids: Vec<String> = rows
                    .iter()
                    .filter_map(|row| project_field(row, "projectId").map(str::to_owned))
                    .collect();
                if !ids.is_empty() {
                    return ids;
                }
            }
        }
    }
    local_project_rows()
        .iter()
        .filter_map(|row| project_field(row, "projectId").map(str::to_owned))
        .take(8)
        .collect()
}

pub fn resolve_new_thread(
    intent: NewThreadIntent<'_>,
    aliases: &HashMap<String, String>,
) -> NewThread {
    intent.resolve(&list_projects(), aliases)
}

pub fn latest_project_id() -> Option<String> {
    thread_rows(None)
        .ok()?
        .iter()
        .find_map(|row| project_field(row, "projectId").map(str::to_owned))
}

/// Open a new fix thread with the report on stdin.
pub fn start_thread(project_dir: &Path, title: &str, message: &str) -> Result<()> {
    let mut command = Command::new(t3_cli_path());
    command
        .args(["thread", "start", "--title", title])
        .arg(project_dir)
        .arg("-");
    run_with_input(command, message).context("t3 thread start failed")
}

/// Bound the wait for repair and clipboard commands, including a child that never reads stdin.
pub(crate) fn run_with_input(mut command: Command, message: &str) -> Result<()> {
    let mut child = command
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    let mut stdin = child.stdin.take().expect("piped stdin");
    let message = message.as_bytes().to_vec();
    let writer = std::thread::spawn(move || stdin.write_all(&message));
    let deadline = Instant::now() + Duration::from_secs(8);
    loop {
        if let Some(status) = child.try_wait()? {
            anyhow::ensure!(status.success(), "Command exited with {status}");
            if writer.is_finished() {
                writer.join().expect("stdin writer panicked")?;
                return Ok(());
            }
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            anyhow::bail!("Command timed out");
        }
        std::thread::sleep(Duration::from_millis(25));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mobile_send_reports_cli_delivery_and_optional_run_id() {
        let sent =
            mobile_send_response("thread".into(), br#"{"delivery":"started","runId":"run"}"#);
        assert_eq!(sent.thread_id, "thread");
        assert_eq!(sent.status, "started");
        assert_eq!(sent.run_id.as_deref(), Some("run"));

        let queued =
            mobile_send_response("thread".into(), br#"{"delivery":"queued","runId":null}"#);
        assert_eq!(queued.status, "queued");
        assert!(queued.run_id.is_none());
    }
}
