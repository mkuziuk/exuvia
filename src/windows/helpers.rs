//! Runtime helpers are independent of template provisioning. Only the runner
//! named by the registered scheduled task has a fixed destination.
use super::{BRIDGE, GUEST_ROOT, INSTALLER, RUNNER, scp_path};
use crate::{Backend, Error, Result, Run, safe_relative, sha256_file, transport, write_json};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

const HELPERS: [&str; 3] = [BRIDGE, INSTALLER, RUNNER];

#[derive(Debug, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
struct FileProof {
    guest_path: String,
    sha256: String,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct Helper {
    source: String,
    placement: String,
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
    resolve(
        &run.id,
        run.state()?.windows_runtime_helpers.as_deref(),
        name,
    )
}

pub(super) fn resolve(id: &str, helpers: Option<&[Helper]>, name: &str) -> Result<String> {
    if !matches!(name, BRIDGE | INSTALLER) {
        return Err(Error::blocked("unknown Windows guest helper"));
    }
    let invalid = || Error::blocked("unverified Windows guest helper identity");
    let records = helpers
        .filter(|v| v.len() == HELPERS.len())
        .ok_or_else(invalid)?;
    for expected in HELPERS {
        let (path, placement) = destination(id, expected);
        if !records.iter().any(|entry| {
            entry.source == expected
                && entry.file.guest_path == path
                && entry.placement == placement
                && crate::sha256_hex(&entry.file.sha256)
        }) {
            return Err(invalid());
        }
    }
    Ok(destination(id, name).0)
}

// Reserve staging without -Force so a pre-existing directory or junction
// blocks the first upload. Only the helpers directory may already exist.
const PREPARE: &str = r#"
    $ErrorActionPreference = "Stop"
    $ProgressPreference = "SilentlyContinue"
    $dir, $runner, $expected = $args
    $run = [IO.Directory]::GetParent($dir)
    for ($p = $run; $null -ne $p; $p = $p.Parent) {
        if ($p.Exists -and ($p.Attributes -band [IO.FileAttributes]::ReparsePoint)) { exit 1 }
    }
    [void](New-Item -ItemType Directory -Path $dir -Force)
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { exit 1 }
    if ((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { exit 1 }
    $staging = New-Item -ItemType Directory -Path (Join-Path $run.FullName 'staging')
    if (-not $staging.PSIsContainer -or ($staging.Attributes -band [IO.FileAttributes]::ReparsePoint)) { exit 1 }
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

fn diagnose(run: &Run, paths: &[&str]) {
    const DIAGNOSE: &str = r#"
        $ProgressPreference = "SilentlyContinue"
        $d = Split-Path -Parent $args[0]
        $probe = Join-Path $d ('write-probe-' + [Guid]::NewGuid().ToString('N') + '.tmp')
        $canWrite = $false; $writeError = ''
        try {
            Set-Content -LiteralPath $probe -Value 'probe' -ErrorAction Stop
            $canWrite = $true
            Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        } catch { $writeError = $_.Exception.Message }
        $files = foreach ($f in $args) {
            [ordered]@{
                guest_path = $f; fileExists = (Test-Path -LiteralPath $f -PathType Leaf)
                fileReadOnly = [bool](Get-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue).IsReadOnly
            }
        }
        $report = [ordered]@{
            directory = $d; directoryExists = (Test-Path -LiteralPath $d -PathType Container)
            directoryWritable = $canWrite; writeError = $writeError; whoami = (whoami)
            elevated = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        }
        if ($args.Count -eq 1) {
            $report.fileExists = $files.fileExists
            $report.fileReadOnly = $files.fileReadOnly
        } else { $report.files = $files }
        $report | ConvertTo-Json -Compress
    "#;
    let report = powershell(run, DIAGNOSE, paths)
        .ok()
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .filter(Value::is_object)
        .unwrap_or_else(|| match paths {
            [path] => json!({"error":"guest diagnostics unavailable", "guest_path":path}),
            _ => json!({"error":"guest diagnostics unavailable", "guest_paths":paths}),
        });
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
            source: source.into(),
            placement: placement.into(),
            file: FileProof {
                guest_path,
                sha256: sha256_file(&local)?,
            },
        });
    }

    // The pinned runner may match the image. Clear the inherited read-only
    // attribute only when it needs replacement, then verify every path again.
    let directory = format!(r"{GUEST_ROOT}\runs\{}\helpers", run.id);
    let (runner, owned) = helpers
        .split_last()
        .filter(|(runner, _)| runner.source == RUNNER)
        .ok_or_else(|| Error::blocked("missing Windows scheduled-task runner"))?;
    let current = powershell(
        run,
        PREPARE,
        &[&directory, &runner.file.guest_path, &runner.file.sha256],
    )?;
    if current != "absent" && !crate::sha256_hex(&current) {
        return Err(Error::blocked(
            "invalid Windows scheduled-task runner hash response",
        ));
    }
    let upload = |batch: &[Helper]| {
        let result = if let [helper] = batch {
            transport::push(run, &root.join(&helper.source), &helper.file.guest_path)
        } else {
            let sources: Vec<_> = batch.iter().map(|h| root.join(&h.source)).collect();
            transport::push_files(run, &sources, &directory)
        };
        result.map_err(|error| {
            let paths: Vec<_> = batch.iter().map(|h| h.file.guest_path.as_str()).collect();
            diagnose(run, &paths);
            Error::blocked(format!(
                "Windows helper upload failed for {} ({error}), see windows-helpers-blocked.json",
                paths.join(", ")
            ))
        })
    };
    if run.backend == Backend::Fusion {
        upload(owned)?;
    } else {
        // KVM checks its lease and opens a separate tunnel for each file.
        for helper in owned {
            upload(std::slice::from_ref(helper))?;
        }
    }
    if !current.eq_ignore_ascii_case(&runner.file.sha256) {
        upload(std::slice::from_ref(runner))?;
    }

    let paths: Vec<_> = helpers.iter().map(|h| h.file.guest_path.as_str()).collect();
    let raw = powershell(run, READBACK, &paths)?;
    let proof: Vec<FileProof> = crate::json::objects(&crate::json::parse(raw.as_bytes())?)
        .ok_or_else(|| Error::blocked("invalid Windows helper readback"))?;
    if proof.iter().ne(helpers.iter().map(|h| &h.file)) {
        return Err(Error::blocked(
            "Windows guest helper hashes did not match their working-tree sources",
        ));
    }
    write_json(
        &run.results()?.join("windows-helpers-ready.json"),
        &json!({"schema": 2, "verified":"guest-sha256-readback", "helpers":helpers}),
    )?;
    run.edit(|s| s.windows_runtime_helpers = Some(helpers))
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
        let resolve_for = |id: &str, entries: Value| {
            let helpers: Vec<Helper> = serde_json::from_value(entries)?;
            resolve(id, Some(&helpers), BRIDGE)
        };
        let resolve_bridge = |entries| resolve_for("run-a", entries);
        assert_eq!(
            resolve_bridge(json!(records)).unwrap(),
            r"C:\ProgramData\maclab\runs\run-a\helpers\bridge-client.ps1"
        );
        assert!(resolve_for("run-b", json!(records)).is_err());
        assert!(resolve("run-a", None, BRIDGE).is_err());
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
