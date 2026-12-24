//! Runtime helpers are independent of template provisioning. Only the runner
//! named by the registered scheduled task has a fixed destination.
use super::{BRIDGE, GUEST_ROOT, INSTALLER, RUNNER, scp_path};
use crate::{Error, Result, Run, env_or, safe_relative, sha256_file, transport, write_json};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

const HELPERS: [&str; 3] = [BRIDGE, INSTALLER, RUNNER];

#[derive(Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
struct FileProof {
    guest_path: String,
    sha256: String,
}

#[derive(Serialize)]
struct Helper {
    source: &'static str,
    placement: &'static str,
    #[serde(flatten)]
    file: FileProof,
}

fn destination(id: &str, name: &str) -> (String, &'static str) {
    if name == RUNNER {
        (format!(r"{GUEST_ROOT}\{name}"), "fixed")
    } else {
        (
            format!(r"{GUEST_ROOT}\runs\{id}\helpers\{name}"),
            "run-owned",
        )
    }
}

pub fn helper(run: &Run, name: &str) -> Result<String> {
    resolve(&run.id, &run.state()?, name)
}

pub(super) fn resolve(id: &str, state: &Value, name: &str) -> Result<String> {
    let legacy_var = match name {
        BRIDGE => "MACLAB_WINDOWS_BRIDGE_CLIENT",
        INSTALLER => "MACLAB_WINDOWS_INSTALLER",
        _ => return Err(Error::blocked("unknown Windows guest helper")),
    };
    let Some(helpers) = state.get("windows_runtime_helpers") else {
        // Only records predating helper uploads use the baked paths. An
        // incomplete or ambiguous upload record must never fall back.
        if state.get("start_requested_at").is_some() {
            return Err(Error::blocked("missing verified Windows run-time helpers"));
        }
        let root = env_or("MACLAB_WINDOWS_GUEST_ROOT", GUEST_ROOT);
        let path = env_or(legacy_var, &format!(r"{root}\{name}"));
        scp_path(&path)?;
        return Ok(path);
    };
    let invalid = || Error::blocked("unverified Windows guest helper identity");
    let records = helpers
        .as_array()
        .filter(|v| v.len() == HELPERS.len())
        .ok_or_else(invalid)?;
    for expected in HELPERS {
        let (path, placement) = destination(id, expected);
        if !records.iter().any(|entry| {
            entry["source"] == expected
                && entry["guest_path"] == path
                && entry["placement"] == placement
                && entry["sha256"].as_str().is_some_and(crate::sha256_hex)
        }) {
            return Err(invalid());
        }
    }
    Ok(destination(id, name).0)
}

const PREPARE: &str = r#"
    $ErrorActionPreference = "Stop"
    $ProgressPreference = "SilentlyContinue"
    $dir, $runner, $expected = $args
    [void](New-Item -ItemType Directory -Path $dir -Force)
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { exit 1 }
    if (Test-Path -LiteralPath $runner -PathType Leaf) {
        $hash = (Get-FileHash -LiteralPath $runner -Algorithm SHA256).Hash
        if ($hash -ne $expected) {
            $item = Get-Item -LiteralPath $runner -Force
            if ($item.IsReadOnly) { $item.IsReadOnly = $false }
        }
        $hash
    } else { "absent" }
"#;

const READBACK: &str = r#"
    $ErrorActionPreference = "Stop"
    $ProgressPreference = "SilentlyContinue"
    $proof = foreach ($file in $args) {
        $hash = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash
        @{ guest_path = $file; sha256 = $hash.ToLowerInvariant() }
    }
    ConvertTo-Json -InputObject @($proof) -Compress
"#;

pub(super) fn powershell(run: &Run, script: &str, args: &[&str]) -> Result<String> {
    let mut command = vec![
        "powershell.exe",
        "-NoLogo",
        "-NoProfile",
        "-NonInteractive",
        "-Command",
        script,
    ];
    command.extend_from_slice(args);
    transport::remote(run, &command)
}

fn diagnose(run: &Run, path: &str) {
    const DIAGNOSE: &str = r#"
        $ProgressPreference = "SilentlyContinue"
        $f = $args[0]
        $d = Split-Path -Parent $f
        $probe = Join-Path $d ('write-probe-' + [Guid]::NewGuid().ToString('N') + '.tmp')
        $canWrite = $false; $writeError = ''
        try {
            Set-Content -LiteralPath $probe -Value 'probe' -ErrorAction Stop
            $canWrite = $true
            Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        } catch { $writeError = $_.Exception.Message }
        [ordered]@{
            directory = $d; directoryExists = (Test-Path -LiteralPath $d -PathType Container)
            fileExists = (Test-Path -LiteralPath $f -PathType Leaf)
            fileReadOnly = [bool](Get-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue).IsReadOnly
            directoryWritable = $canWrite; writeError = $writeError; whoami = (whoami)
            elevated = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        } | ConvertTo-Json -Compress
    "#;
    let report = powershell(run, DIAGNOSE, &[path])
        .ok()
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .filter(Value::is_object)
        .unwrap_or_else(|| json!({"error":"guest diagnostics unavailable", "guest_path":path}));
    let _ = write_json(
        &run.recovery_dir().join("windows-helpers-blocked.json"),
        &report,
    );
}

pub fn ship_helpers(run: &Run) -> Result<()> {
    let root = safe_relative(&run.config.home, "libexec/guest/windows")?;
    let mut helpers = Vec::new();
    for source in HELPERS {
        let local = safe_relative(&root, source)?;
        if !local.is_file() {
            return Err(Error::blocked(format!(
                "missing Windows run-time helper {source}"
            )));
        }
        let (guest_path, placement) = destination(&run.id, source);
        scp_path(&guest_path)?;
        helpers.push(Helper {
            source,
            placement,
            file: FileProof {
                guest_path,
                sha256: sha256_file(&local)?,
            },
        });
    }

    // The pinned runner may match the image. Clear the inherited read-only
    // attribute only when it needs replacement, then verify every path again.
    let directory = format!(r"{GUEST_ROOT}\runs\{}\helpers", run.id);
    let runner = &helpers
        .iter()
        .find(|h| h.source == RUNNER)
        .ok_or_else(|| Error::blocked("missing Windows scheduled-task runner"))?
        .file;
    let current = powershell(
        run,
        PREPARE,
        &[&directory, &runner.guest_path, &runner.sha256],
    )?;
    if current != "absent" && !crate::sha256_hex(&current) {
        return Err(Error::blocked(
            "invalid Windows scheduled-task runner hash response",
        ));
    }
    for helper in &helpers {
        if helper.source == RUNNER && current.eq_ignore_ascii_case(&runner.sha256) {
            continue;
        }
        if let Err(error) = transport::push(run, &root.join(helper.source), &helper.file.guest_path)
        {
            diagnose(run, &helper.file.guest_path);
            return Err(Error::blocked(format!(
                "Windows helper upload failed for {} ({error}), see windows-helpers-blocked.json",
                helper.source
            )));
        }
    }

    let paths: Vec<_> = helpers.iter().map(|h| h.file.guest_path.as_str()).collect();
    let proof: Vec<FileProof> = serde_json::from_str(&powershell(run, READBACK, &paths)?)?;
    if proof.iter().ne(helpers.iter().map(|h| &h.file)) {
        return Err(Error::blocked(
            "Windows guest helper hashes did not match their working-tree sources",
        ));
    }
    write_json(
        &run.results()?.join("windows-helpers-ready.json"),
        &json!({"schema": 2, "verified":"guest-sha256-readback", "helpers":helpers}),
    )?;
    run.update(json!({"windows_runtime_helpers": helpers}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recorded_helpers_must_be_complete_and_exactly_scoped_to_the_run() {
        let records = HELPERS.map(|source| {
            let (path, placement) = destination("run-a", source);
            json!({"source":source, "guest_path":path, "placement":placement, "sha256":"a".repeat(64)})
        });
        let resolve_bridge =
            |entries: Value| resolve("run-a", &json!({"windows_runtime_helpers":entries}), BRIDGE);
        assert_eq!(
            resolve_bridge(json!(records)).unwrap(),
            r"C:\ProgramData\maclab\runs\run-a\helpers\bridge-client.ps1"
        );
        assert!(resolve("run-b", &json!({"windows_runtime_helpers":records}), BRIDGE).is_err());
        assert!(resolve_bridge(Value::Null).is_err());
        assert!(resolve_bridge(json!(&records[..2])).is_err());
        let mut entries = json!(records);
        entries[0] = entries[1].clone();
        assert!(resolve_bridge(entries).is_err());
        for (field, invalid) in [
            ("guest_path", r"C:\Temp\other.ps1"),
            ("sha256", "bad"),
            ("placement", "fixed"),
        ] {
            let mut entries = json!(records);
            entries[0][field] = json!(invalid);
            assert!(resolve_bridge(entries).is_err());
        }
    }
}
