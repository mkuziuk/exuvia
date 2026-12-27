//! Ubuntu desktop checks and post-launch evidence, shared by Tart and KVM.

use serde_json::{Value, json};

use crate::lifecycle::{Deadline, poll};
use crate::{
    Error, Outcome, Result, Run, atomic_write, env_or, pins, safe_relative, timeline, workflow,
    write_json,
};

const ID: &[&str] = &["/usr/bin/id", "-u", "admin"];

pub fn ui_path() -> String {
    env_or("EXUVIA_LINUX_UI", "/usr/local/bin/exuvia-linux-ui")
}

fn checked_uid(value: Option<u64>) -> Result<u64> {
    value
        .filter(|u| (1..=999_999).contains(u))
        .ok_or_else(|| Error::blocked("could not resolve Linux desktop user"))
}

fn desktop_uid(run: &Run) -> Result<u64> {
    let (status, raw) = Deadline::new(run.config.session_timeout()?).probe(run, ID)?;
    checked_uid(raw.parse().ok().filter(|_| status == 0))
}

fn session_env(uid: u64) -> Vec<String> {
    vec![
        "/usr/bin/env".into(),
        "DISPLAY=:0".into(),
        "XAUTHORITY=/home/admin/.Xauthority".into(),
        "XDG_SESSION_TYPE=x11".into(),
        format!("XDG_RUNTIME_DIR=/run/user/{uid}"),
        format!("DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/{uid}/bus"),
    ]
}

pub fn desktop_env(run: &Run) -> Result<Vec<String>> {
    let uid = match run.state()?.desktop_uid {
        Some(id) => checked_uid(Some(id))?,
        None => desktop_uid(run)?,
    };
    Ok(session_env(uid))
}

fn with_env<'a>(env: &'a [String], args: &[&'a str]) -> Vec<&'a str> {
    env.iter()
        .map(String::as_str)
        .chain(args.iter().copied())
        .collect()
}

pub fn admin_session(listing: &str, uid: Option<u64>) -> Option<&str> {
    let mut matched = listing.lines().filter_map(|line| {
        let mut fields = line.split_whitespace();
        let id = fields.next()?;
        let user = fields.next()?;
        (fields.next()? == "admin" && fields.next()? == "seat0").then_some((id, user))
    });
    let (id, user) = matched.next()?;
    (matched.next().is_none()
        && uid.is_none_or(|uid| user.parse::<u64>() == Ok(uid))
        && id.len() <= 64
        && id.bytes().all(|c| c.is_ascii_alphanumeric()))
    .then_some(id)
}

fn session_valid(properties: &str) -> bool {
    const REQUIRED: [&str; 6] = [
        "Name=admin",
        "Seat=seat0",
        "Active=yes",
        "Remote=no",
        "State=active",
        "Type=x11",
    ];
    let lines: Vec<_> = properties.lines().collect();
    lines.len() == REQUIRED.len() && REQUIRED.iter().all(|field| lines.contains(field))
}

fn session(run: &Run) -> Result<u64> {
    // One SSH connection per attempt. NUL separates the UID, GDM and raw
    // listing, queried ID and properties. Recheck the selection on the host.
    const PROBE: &str = concat!(
        r#"uid=$(/usr/bin/id -u admin) || exit 10; printf '%s\000' "$uid"; "#,
        "/usr/bin/systemctl is-active gdm3 || exit 11; ",
        r#"list=$(/usr/bin/loginctl list-sessions --no-legend --no-pager); rc=$?; "#,
        r#"printf '%s\000' "$list"; [ "$rc" = 0 ] || exit 12; "#,
        r#"id=$(printf '%s\n' "$list" | /usr/bin/awk -v uid="$uid" '"#,
        r#"$3=="admin" && $4=="seat0" { n++; if ($2==uid) id=$1 } "#,
        r#"END { if (n==1 && id ~ /^[A-Za-z0-9]+$/) print id }') || exit 12; "#,
        r#"[ -n "$id" ] || exit 12; printf '%s\000' "$id"; "#,
        r#"exec /usr/bin/loginctl show-session "$id" --property=Name --property=Seat "#,
        "--property=Active --property=Remote --property=State --property=Type",
    );
    let seconds = run.config.session_timeout()?;
    let mut uid = None;
    let mut probe = String::new();
    let mut queried = String::new();
    let mut properties = String::new();
    let ready = poll(seconds, |deadline| {
        let (code, output) = deadline.probe(run, &["/bin/sh", "-c", PROBE])?;
        if code == 255 && output.is_empty() {
            // A dropped SSH connection supplies no newer session evidence.
            return Ok(false);
        }
        let mut fields = output.splitn(4, '\0');
        let observed = checked_uid(fields.next().and_then(|raw| raw.parse().ok()))?;
        // Keep the first resolved identity through a slow autologin.
        let expected = *uid.get_or_insert(observed);
        probe = fields.next().unwrap_or_default().into();
        queried = fields.next().unwrap_or_default().into();
        properties = fields.next().unwrap_or_default().into();
        let Some(listing) = probe.strip_prefix("active\n").filter(|_| code == 0) else {
            return Ok(false);
        };
        Ok(observed == expected
            && admin_session(listing, Some(expected)) == Some(queried.as_str())
            && session_valid(&properties))
    })?;

    if !ready {
        let (gdm, listing) = probe.split_once('\n').unwrap_or((&probe, ""));
        let note = format!(
            "waited {seconds}s for the admin seat0 X11 session\nsystemctl is-active gdm3: {}\nloginctl list-sessions:\n{}\nloginctl show-session {}:\n{}\n",
            or_none(gdm),
            or_none(listing),
            if queried.is_empty() {
                "<none matched admin/seat0>"
            } else {
                &queried
            },
            if properties.is_empty() {
                "<not queried>"
            } else {
                &properties
            }
        );
        atomic_write(
            &run.results()?.join("linux-session-blocked.txt"),
            note.as_bytes(),
        )?;
        return Err(Error::blocked(if gdm == "active" {
            "the local admin X11 session was not active on seat0"
        } else {
            "GDM did not become active"
        }));
    }
    let uid = checked_uid(uid)?;
    write_json(
        &run.results()?.join("linux-session-ready.json"),
        &json!({
            "session_id":queried, "user":"admin", "uid":uid, "seat":"seat0",
            "active":true, "remote":false, "state":"active", "type":"x11"
        }),
    )?;
    run.edit(|s| s.desktop_uid = Some(uid))?;
    Ok(uid)
}

fn or_none(text: &str) -> &str {
    if text.is_empty() { "<no answer>" } else { text }
}

fn healthy(raw: &str) -> Result<bool> {
    let Ok(value) = crate::json::parse(raw.as_bytes()) else {
        return Ok(false);
    };
    let data = &value["data"];
    // A successful older helper has no profile proof. Waiting for the
    // desktop cannot upgrade it or repair the permissions in a clone.
    if value["success"] == true && data["profile_writable"] != true {
        return Err(Error::blocked(
            "could not prove a writable /home/admin/.config as admin. Please rebuild the Linux template",
        ));
    }
    Ok(value["success"] == true
        && data["session_type"] == "x11"
        && data["display"] == ":0"
        && data["atspi"] == true
        && data["capture"] == true
        && data["input"] == true
        && data["resolution"] == pins::LINUX_DISPLAY)
}

fn stack(run: &Run, env: &[String]) -> Result<()> {
    let ui = ui_path();
    // Keep the command outside the shell source. Its path may contain spaces.
    let argv = with_env(
        env,
        &[
            "/bin/sh",
            "-c",
            r#"/usr/bin/test -S "$XDG_RUNTIME_DIR/bus" || exit 13; /usr/bin/xdpyinfo >/dev/null || exit 14; "$@" || exit 15"#,
            "sh",
            &ui,
            "health",
            "--json",
        ],
    );
    let seconds = run.config.session_timeout()?;
    let mut health = String::new();
    let mut stage = 13;
    let ready = poll(seconds, |deadline| {
        let (status, response) = deadline.probe(run, &argv)?;
        match status {
            0 | 15 => {
                health = response;
                stage = 15;
                if status != 0 {
                    return Ok(false);
                }
                healthy(&health)
            }
            _ => {
                // Transport errors leave even the first check unproved.
                stage = if status == 14 { 14 } else { 13 };
                Ok(false)
            }
        }
    });
    if !health.is_empty() {
        atomic_write(
            &run.results()?.join("linux-ui-ready.json"),
            health.as_bytes(),
        )?;
    }
    if let Err(error) = &ready {
        atomic_write(
            &run.results()?.join("linux-stack-blocked.txt"),
            error.message.as_bytes(),
        )?;
    }
    if !ready? {
        let note = format!(
            "waited {seconds}s for the session bus, X display and AT-SPI stack\nlast failing stage: {stage} (13=D-Bus, 14=X11, 15=AT-SPI UI health)\nlast UI health answer:\n{}\n",
            or_none(&health)
        );
        atomic_write(
            &run.results()?.join("linux-stack-blocked.txt"),
            note.as_bytes(),
        )?;
        return Err(Error::blocked(match stage {
            13 => "the admin D-Bus session bus was unavailable",
            14 => "the X11 display could not be queried",
            _ => "AT-SPI UI health did not pass",
        }));
    }
    Ok(())
}

fn capture_proof(stats: &str) -> Option<Value> {
    let mut fields = stats.split_ascii_whitespace();
    let resolution = fields.next()?;
    let colors: u64 = fields.next()?.parse().ok()?;
    let variance: f64 = fields.next()?.parse().ok()?;
    if resolution != pins::LINUX_DISPLAY
        || colors < 2
        || !variance.is_finite()
        || variance <= 0.000001
        || fields.next().is_some()
        || stats.contains(['\n', '\r'])
    {
        return None;
    }
    Some(
        json!({"resolution":resolution,"colors":colors,"standard_deviation":variance,"nonblank":true}),
    )
}

fn capture(run: &Run, env: &[String]) -> Result<()> {
    let argv = with_env(
        env,
        &[
            "/bin/sh",
            "-c",
            r#"/usr/bin/scrot --overwrite "$1" >/dev/null && /usr/bin/identify -format "$2" "$1""#,
            "sh",
            "/tmp/exuvia-readiness.png",
            "%wx%h %k %[fx:standard_deviation]",
        ],
    );
    let seconds = run.config.session_timeout()?;
    let mut stats = String::new();
    if !poll(seconds, |deadline| {
        let (code, output) = deadline.probe(run, &argv)?;
        stats = output;
        if code == 0
            && let Some(proof) = capture_proof(&stats)
        {
            write_json(&run.results()?.join("linux-capture-ready.json"), &proof)?;
            return Ok(true);
        }
        Ok(false)
    })? {
        let note = format!(
            "waited {seconds}s for a nonblank {} capture\nlast identify output: {}\n",
            pins::LINUX_DISPLAY,
            or_none(&stats)
        );
        atomic_write(
            &run.results()?.join("linux-capture-blocked.txt"),
            note.as_bytes(),
        )?;
        return Err(Error::blocked(
            "the nonblank fixed-resolution X11 capture gate did not pass",
        ));
    }
    Ok(())
}

fn os_version(raw: &str) -> String {
    // os-release is guest data. Never source it in a host shell.
    let field = |key| {
        raw.lines()
            .find_map(|s| s.strip_prefix(key))
            .map(|s| s.trim_matches('"'))
    };
    match (field("PRETTY_NAME="), field("NAME="), field("VERSION_ID=")) {
        (Some(name), _, _) => name.into(),
        (_, Some(name), Some(version)) => format!("{name} {version}"),
        _ => "unknown".into(),
    }
}

pub fn readiness(run: &Run, machine: &[u8]) -> Result<crate::lifecycle::Guest> {
    let expected = run.state()?.checked_target()?.architecture;
    let architecture = machine.strip_suffix(b"\n").unwrap_or(machine);
    if architecture != expected.as_bytes() {
        return Err(Error::blocked(format!(
            "Linux guest architecture was not {expected}"
        )));
    }
    if run.linux_x64 {
        let probe = Deadline::new(run.config.session_timeout()?)
            .output(run, &["/usr/local/libexec/exuvia/check-linux-x64"])?;
        atomic_write(&run.results()?.join("linux-x64-ready.txt"), &probe.stdout)?;
        atomic_write(&run.results()?.join("linux-x64.stderr.log"), &probe.stderr)?;
        let token = probe.stdout.strip_suffix(b"\n").unwrap_or(&probe.stdout);
        if !probe.status.success() || token != b"exuvia-rosetta-x86_64" {
            return Err(Error::blocked(
                "Linux x64 runtime did not execute the translated loader",
            ));
        }
    }
    let env = session_env(session(run)?);
    // Both probes use the confirmed login session. Neither sends input.
    run.independent(|| stack(run, &env), || capture(run, &env))?;
    let output = Deadline::new(run.config.session_timeout()?).output(
        run,
        &with_env(
            &env,
            &[
                "/bin/sh",
                "-c",
                "/usr/bin/xdotool mousemove_relative --sync 0 0 >/dev/null 2>&1 || exit 17; /usr/bin/cat /etc/os-release || exit 18",
            ],
        ),
    )?;
    atomic_write(&run.results()?.join("guest-os-release.txt"), &output.stdout)?;
    if !output.status.success() {
        return Err(Error::blocked(if output.status.code() == Some(17) {
            "the X11 input gate did not pass"
        } else {
            "Linux guest readiness could not be established"
        }));
    }
    Ok(crate::lifecycle::Guest {
        architecture: expected.into(),
        guest_version: os_version(&String::from_utf8_lossy(&output.stdout)),
        guest_session: Some("x11".into()),
        ui_driver_version: None,
        fusion: None,
    })
}

pub fn capture_desktop(run: &Run, remote: &str) -> Result<()> {
    let env = desktop_env(run)?;
    let args = with_env(&env, &["/usr/bin/scrot", "--overwrite", remote]);
    if !Deadline::new(run.config.ui_timeout()?)
        .output(run, &args)?
        .status
        .success()
    {
        return Err(Error::blocked("could not capture the X11 desktop"));
    }
    Ok(())
}

pub fn blocked_evidence(run: &Run, index: u64) -> Result<()> {
    if run.secret_bearing()? {
        return Err(Error::blocked(
            "post-launch evidence requires a non-secret run",
        ));
    }
    let env = desktop_env(run)?;
    let remote = format!("/tmp/exuvia-post-launch-blocked-{index}.png");
    let screenshot = format!("evidence/post-launch-blocked-{index}.png");
    let windows = format!("evidence/post-launch-blocked-{index}-windows.json");
    let png = safe_relative(run.results()?, &screenshot)?;
    let list = safe_relative(run.results()?, &windows)?;
    let timeout = run.config.ui_timeout()?;
    let inspect = |args: &[&str]| {
        Deadline::new(timeout)
            .output(run, &with_env(&env, args))
            .ok()
            .filter(|o| o.status.success())
    };
    let shot_ok = !png.try_exists()?
        && capture_desktop(run, &remote).is_ok()
        && workflow::pull_png(run, &remote, &png, None).is_ok();
    let list_ok = !list.try_exists()?
        && inspect(&[&ui_path(), "windows", "--json"])
            .and_then(|output| crate::json::parse(&output.stdout).ok())
            .filter(|value| value["success"] == true && value["data"]["applications"].is_array())
            .is_some_and(|value| write_json(&list, &value).is_ok());

    let description = match (shot_ok, list_ok) {
        (true, true) => {
            "The UI command failed after launch. The harness retained a best-effort desktop screenshot and fresh AT-SPI/X11 window inventory."
        }
        (true, false) => {
            "The UI command failed after launch. The harness retained a best-effort desktop screenshot, but window inventory failed."
        }
        (false, true) => {
            "The UI command failed after launch. The harness retained a fresh AT-SPI/X11 window inventory, but screenshot capture failed."
        }
        (false, false) => {
            "The UI command failed after launch, and both best-effort screenshot and window-inventory capture also failed."
        }
    };
    timeline::add(
        &run.id,
        run.results()?,
        "Post-launch UI blocked",
        description,
        Outcome::Blocked,
        timeline::Evidence {
            screenshot: if shot_ok { screenshot } else { String::new() },
            accessibility: if list_ok { windows } else { String::new() },
            ..Default::default()
        },
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn exact_local_session_only() {
        let session = "c1 1000 admin seat0 tty2";
        assert_eq!(admin_session(session, Some(1000)), Some("c1"));
        assert_eq!(admin_session(session, Some(1001)), None);
        assert_eq!(
            admin_session(&format!("{session}\n2 1000 admin seat0 tty3"), Some(1000)),
            None
        );
        let properties = "Active=yes\nName=admin\nType=x11\nState=active\nRemote=no\nSeat=seat0";
        assert!(session_valid(properties));
        assert!(!session_valid(&format!("{properties}\nActive=no")));
    }

    #[test]
    fn a_health_response_cannot_override_a_failed_input_check() {
        let valid = format!(
            r#"{{"success":true,"data":{{"session_type":"x11","display":":0","atspi":true,"capture":true,"input":true,"profile_writable":true,"resolution":"{}"}}}}"#,
            pins::LINUX_DISPLAY,
        );
        assert!(healthy(&valid).unwrap());
        for replacement in [
            "",
            r#""profile_writable":false,"#,
            r#""profile_writable":1,"#,
        ] {
            assert!(healthy(&valid.replace(r#""profile_writable":true,"#, replacement)).is_err());
        }
        assert!(
            !healthy(&valid.replace(r#""input":true"#, r#""input":false,"input":true"#)).unwrap()
        );
    }

    #[test]
    fn nonblank_capture_requires_a_single_finite_measurement() {
        assert!(capture_proof("1440x900 256 0.125").is_some());
        for stats in [
            "1440x900 1 0.5",
            "1440x900 2 0.000001",
            "1440x900 2 NaN",
            "1440x900 2 inf",
            "1440x900 2 0.1 0.1",
            "1440x900\n2 0.1",
            "800x600 20 0.1",
        ] {
            assert!(capture_proof(stats).is_none());
        }
    }

    #[test]
    fn os_release_is_read_as_text() {
        assert_eq!(
            os_version("NAME=\"Ubuntu\"\nVERSION_ID=24.04"),
            "Ubuntu 24.04"
        );
        assert_eq!(os_version("PRETTY_NAME=\"$(echo nope)\"\n"), "$(echo nope)");
    }
}
