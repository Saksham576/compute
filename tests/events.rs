//! `compute events --exec`, with a script in place of SSH.
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

const FIRST: &str = "01797914845536547937";
const SECOND: &str = "01797914845536547938";

fn script(path: &Path, body: &str) {
    fs::write(path, format!("#!/bin/sh\n{body}")).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
}

struct Client(PathBuf);

impl Client {
    /// A client whose SSH notes its arguments, prints the file named after
    /// the attempt and ends with the status in it.
    fn new(name: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("compute-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(dir.join("bin")).unwrap();
        script(
            &dir.join("bin/ssh"),
            r#"echo "$*" >> "$HOME/calls"
n=$(wc -l < "$HOME/calls")
cat "$HOME/stream$n"
exit "$(cat "$HOME/status$n")"
"#,
        );
        script(
            &dir.join("handler"),
            r#"read -r json
echo "$1 $COMPUTE_EVENT $COMPUTE_EVENT_TITLE $COMPUTE_EVENT_NOTIFY $json" >> "$HOME/handled"
! test -e "$HOME/broken"
"#,
        );
        Self(dir)
    }

    fn answer(&self, attempt: u32, stream: &str, status: u8) {
        fs::write(self.0.join(format!("stream{attempt}")), stream).unwrap();
        fs::write(self.0.join(format!("status{attempt}")), status.to_string()).unwrap();
    }

    fn run(&self) -> Output {
        let path = std::env::var("PATH").unwrap();
        Command::new(env!("CARGO_BIN_EXE_compute"))
            .args(["events", "--exec"])
            .arg(self.0.join("handler"))
            .arg("argument")
            .env("PATH", format!("{}/bin:{path}", self.0.display()))
            .env("HOME", &self.0)
            .env_remove("XDG_STATE_HOME")
            .env("COMPUTE_SCHEDULER", "invalid-test")
            .output()
            .unwrap()
    }

    fn read(&self, name: &str) -> String {
        fs::read_to_string(self.0.join(name)).unwrap_or_default()
    }

    fn position(&self) -> String {
        self.read(".local/state/compute/events/invalid-test")
    }
}

impl Drop for Client {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn event(title: &str, cursor: &str) -> String {
    format!("event=finished\nnotify=1\ntitle={title}\njson={{\"n\":1}}\ncursor={cursor}\n\n")
}

#[test]
fn a_reconnected_client_goes_on_where_it_stopped() {
    let client = Client::new("follow");
    let mut stream = format!("cursor={FIRST}\n\n{}", event("first job", SECOND));
    // The connection drops in the middle of the next event.
    stream += "event=finished\ntitle=cut";
    client.answer(1, &stream, 255);
    // A scheduler that refuses the command ends the run.
    client.answer(2, "", 1);
    let output = client.run();
    assert!(!output.status.success());
    let errors = String::from_utf8_lossy(&output.stderr).into_owned();
    assert!(errors.contains("no connection to invalid-test"), "{errors}");
    assert!(errors.contains("cannot follow events"), "{errors}");
    let handled = client.read("handled");
    assert_eq!(handled, "argument finished first job 1 {\"n\":1}\n");
    assert_eq!(client.position(), SECOND);
    let calls = client.read("calls");
    let calls: Vec<_> = calls.lines().collect();
    assert!(calls[0].ends_with("compute scheduler events --raw"));
    assert!(calls[1].ends_with(&format!("events --raw --since {SECOND}")));
    // Nothing may ask for a password behind the user's back.
    assert!(calls[0].contains("BatchMode=yes"));
}

#[test]
fn a_failed_command_sees_the_event_again() {
    let client = Client::new("repeat");
    let stream = format!("cursor={FIRST}\n\n{}", event("job", SECOND));
    client.answer(1, &stream, 0);
    fs::write(client.0.join("broken"), "").unwrap();
    let output = client.run();
    assert!(!output.status.success());
    let errors = String::from_utf8_lossy(&output.stderr);
    assert!(errors.contains("this event will be repeated"), "{errors}");
    assert_eq!(client.position(), FIRST);
    fs::remove_file(client.0.join("broken")).unwrap();
    client.answer(2, &event("job", SECOND), 0);
    client.run();
    assert_eq!(client.read("handled").lines().count(), 2);
    assert_eq!(client.position(), SECOND);
}

#[test]
fn a_scheduler_cannot_set_other_variables() {
    let client = Client::new("variables");
    client.answer(1, &format!("event=x\nLD_PRELOAD=x\ncursor={FIRST}\n\n"), 0);
    let output = client.run();
    let errors = String::from_utf8_lossy(&output.stderr);
    assert!(errors.contains("invalid event"), "{errors}");
    assert_eq!(client.read("handled"), "");
}
