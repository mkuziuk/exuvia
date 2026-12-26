//! Current run records. Only the controller owns lifecycle transitions and receipts.
mod application;
mod credentials;
mod lifecycle;
use crate::model::RemoteShell;
use application::Application;
pub use application::Installation;
pub use credentials::Credentials;
use lifecycle::Lifecycle;

use crate::{Backend, Error, Outcome, Platform, Result, Status, Target, Timestamp, checked_path};
use serde::{Deserialize, Serialize};
#[cfg(test)]
use serde_json::json;
use serde_json::{Map, Value};
use std::path::PathBuf;

const SCHEMA: u8 = 2;

/// A guarded command may recover a damaged record at claim time only.
/// Once restricted to ownership, no later write can re-enable guest access.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Access {
    Normal,
    Guarded,
    Cleanup,
    OwnershipOnly,
}

// Allow absence without accepting null as a valid receipt. A field that
// explicitly allows null (such as the retired HWND) uses Option<Option<T>>.
pub(crate) fn present<'de, T: Deserialize<'de>, D: serde::Deserializer<'de>>(
    d: D,
) -> std::result::Result<Option<T>, D::Error> {
    T::deserialize(d).map(Some)
}

fn zero(n: &u64) -> bool {
    *n == 0
}

// Missing fields are distinct from explicit nulls. Name the
// adapter alongside its proofs so recovery can set unrelated data aside.
macro_rules! run_state {
    (
        context { $($param:ident: $value:ty,)* }
        ownership { $($key:ident: $ty:ty $(=> $backend:ident)?,)* }
        observations { $($obs:ident: $kind:ty,)* }
    ) => {
        /// Every normal command uses the complete context captured at creation.
        /// Ownership-only recovery withholds it as a unit.
        #[derive(Debug, Serialize, Deserialize)]
        pub struct RunContext {
            $(pub $param: $value,)*
        }

        #[derive(Debug, Serialize, Deserialize)]
        pub struct RunState {
            pub state_schema: u8,
            pub run_id: String,
            #[serde(flatten)]
            lifecycle: Lifecycle,
            #[serde(flatten)]
            context: Option<RunContext>,
            pub result_dir: PathBuf,
            // A missing or malformed stamp cannot identify any directory.
            #[serde(default)]
            pub result_directory: Option<DirectoryId>,
            pub platform: Platform,
            pub hypervisor: Backend,
            pub execution_host: String,
            #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
            pub linux_x64: Option<bool>,
            pub vm_name: String,
            pub launch_label: String,
            $(
                #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
                pub $key: Option<$ty>,
            )*
            $(
                #[serde(default, deserialize_with = "present", skip_serializing_if = "Option::is_none")]
                pub $obs: Option<$kind>,
            )*
            #[serde(default, skip_serializing_if = "zero")]
            pub ui_failure_evidence_count: u64,
            // Future fields and uninterpreted evidence survive state changes.
            #[serde(flatten)]
            pub extra: Map<String, Value>,
        }

        impl RunState {
            pub fn created(id: &str, target: &Target, linux_x64: bool, result_dir: PathBuf, context: RunContext) -> Self {
                let guest = crate::identity(target.platform, id);
                let mut state = Self {
                    state_schema: SCHEMA,
                    run_id: id.into(),
                    lifecycle: Lifecycle::Created,
                    context: Some(context),
                    result_dir,
                    result_directory: None,
                    platform: target.platform,
                    hypervisor: target.backend,
                    execution_host: target.host.clone(),
                    linux_x64: (target.platform == Platform::Linux).then_some(linux_x64),
                    vm_name: guest.vm,
                    launch_label: guest.label,
                    $($key: None,)*
                    $($obs: None,)*
                    ui_failure_evidence_count: 0,
                    extra: Map::new(),
                };
                state.credentials = Some(Credentials::Unused {});
                state.application = Some(Application::Idle {});
                state
            }
        }

        const PROOFS: &[(Backend, &str)] = &[
            $($( (Backend::$backend, stringify!($key)), )?)*
        ];
        const OBSERVATIONS: &[&str] = &[
            $(stringify!($param),)* $(stringify!($obs),)* "ui_failure_evidence_count",
        ];
    };
}

run_state! {
    context {
        started_at: Timestamp,
        expected_architecture: String,
        ssh_user: String,
        ssh_authentication: String,
        known_hosts: String,
        remote_shell: RemoteShell,
        template_name: String,
        template_manifest: String,
        runner_lease_seconds: u64,
        repo: String,
        repo_slug: String,
        origin: String,
        revision: String,
        dirty: bool,
        secret_scope: String,
        ui_driver: String,
    }
    ownership {
        start_requested_at: Timestamp,
        blocked_reason: String,

        tart_clone_confirmed: bool => Tart,
        tart_delete_pending: bool => Tart,
        vm_dir: String => Fusion,
        vmx_path: String => Fusion,
        fusion_directory: DirectoryId => Fusion,
        fusion_delete_directory: DirectoryId => Fusion,
        clone_type: String => Fusion,
        runner_protocol: u8 => Kvm,
        runner_owner: String => Kvm,
    }
    observations {
        video: crate::video::Video,
        template_vmx: String,
        fusion_snapshot: String,
        runner_template_sha256: String,
        runner_lease_at: u64,
        credentials: Credentials,
        application: Application,

        ip: std::net::IpAddr,
        desktop_uid: u64,
        windows_runtime_helpers: Vec<crate::windows::Helper>,
        windows_hwnd: Option<String>,
        windows_window_title: Option<String>,
        windows_app: Option<String>,

        secure_snapshot_sha256: String,
        collect_start_at: Timestamp,
        collected_at: Timestamp,
        outcome: Outcome,
        reported_at: Timestamp,
    }
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DirectoryId {
    pub dev: String,
    pub ino: String,
}

impl RunState {
    // Serde accepts positional arrays for structs and tagged variants. Check
    // the original document once, before deserializing any nested receipt.
    fn from_record(record: &Value) -> Option<Self> {
        // A missing directory stamp is explicitly represented by null.
        if record["result_directory"].is_array() {
            return None;
        }
        for path in [
            "/fusion_directory",
            "/fusion_delete_directory",
            "/session",
            "/session/guest",
            "/session/guest/fusion",
            "/application",
            "/application/installation",
            "/application/previous",
            "/application/launch",
            "/application/setup",
            "/credentials",
            "/video",
        ] {
            if record.pointer(path).is_some_and(|v| !v.is_object()) {
                return None;
            }
        }
        let state: Self = crate::json::object(record)?;
        match (
            state.platform,
            state.context.as_ref().map(|ctx| ctx.remote_shell),
        ) {
            (_, None)
            | (Platform::Windows, Some(RemoteShell::WindowsPowerShell | RemoteShell::PowerShell))
            | (Platform::Macos | Platform::Linux, Some(RemoteShell::Posix)) => Some(state),
            _ => None,
        }
    }

    fn ownership_only(mut record: Value) -> Result<Self> {
        let invalid = || Error::blocked("invalid recorded ownership");
        let backend = Backend::deserialize(&record["hypervisor"]).map_err(|_| invalid())?;
        let status = Status::deserialize(&record["status"]).map_err(|_| invalid())?;
        let fields = record.as_object_mut().ok_or_else(invalid)?;
        // A missing or malformed stamp can never authorize evidence I/O.
        if fields
            .get("result_directory")
            .is_some_and(|id| crate::json::object::<DirectoryId>(id).is_none())
        {
            fields.remove("result_directory");
        }
        // A preflight marker matters only while still in Created. A failed
        // Fusion clone also vetoes deletion even if a VMX later appears.
        let mut opaque = Map::new();
        let mut set_aside = |key: &str| {
            if let Some((key, raw)) = fields.remove_entry(key) {
                opaque.insert(key, raw);
            }
        };
        if status != Status::Created {
            set_aside("start_requested_at");
        }
        if backend != Backend::Fusion {
            set_aside("blocked_reason");
        }
        for key in OBSERVATIONS {
            set_aside(key);
        }
        for &(adapter, key) in PROOFS {
            if backend != adapter {
                set_aside(key);
            }
        }
        let mut state = if let Some(state) = Self::from_record(&record) {
            state
        } else {
            // Corrupt session telemetry cannot grant live access, change a
            // preflight collision into an owned VM, or reopen a deleted run.
            let fields = record.as_object_mut().ok_or_else(invalid)?;
            if let Some(raw) = fields.remove("session") {
                fields.entry("damaged_session").or_insert(raw);
            }
            match status {
                Status::Created => (),
                Status::Deleted => return Err(invalid()),
                _ => {
                    fields.insert("status".into(), Value::from(Status::Stopping.as_str()));
                    fields.insert("session".into(), Value::Object(Map::new()));
                }
            }
            Self::from_record(&record).ok_or_else(invalid)?
        };
        state.extra.extend(opaque);
        // Deletion replaces finished_at and a guarded finish replaces outcome.
        // Repairing either field must not make a later rerender eligible to pass.
        if state.blocked_reason.is_none() && !state.extra.contains_key("blocked_reason") {
            state.blocked_reason =
                Some("Damaged run state required ownership-only cleanup.".into());
        }
        Ok(state)
    }

    pub fn decode(record: Value, id: &str, access: Access) -> Result<(Self, Access)> {
        // A version change never grants ownership of a foreign record.
        if record.get("state_schema").and_then(Value::as_u64) != Some(SCHEMA.into())
            || record.get("identity_schema").is_some()
            || record.get("recovery_only").is_some()
        {
            return Err(Error::blocked("unsupported run state version"));
        }
        // Once restricted, later writes cannot restore SSH access.
        let complete = if access == Access::OwnershipOnly {
            None
        } else {
            Self::from_record(&record).filter(|s| {
                s.context.is_some() && s.application.is_some() && s.secret_bearing().is_ok()
            })
        };
        let (state, next) = match complete {
            Some(state) if access == Access::Guarded => (state, Access::Normal),
            Some(state) => (state, access),
            None if access == Access::Normal => {
                return Err(Error::blocked("invalid recorded run state"));
            }
            None => (Self::ownership_only(record)?, Access::OwnershipOnly),
        };
        if state.run_id != id {
            return Err(Error::blocked(
                "recorded run ID does not match the requested ID",
            ));
        }
        let result = &state.result_dir;
        if !result.is_absolute()
            || result.parent().is_none()
            || result.file_name().and_then(|s| s.to_str()) != Some(id)
        {
            return Err(Error::blocked("invalid recorded result directory"));
        }
        checked_path(result)?;
        Ok((state, next))
    }

    pub fn context(&self) -> Result<&RunContext> {
        self.context
            .as_ref()
            .ok_or_else(|| Error::blocked("run context unavailable during ownership-only cleanup"))
    }

    pub fn checked_target(&self) -> Result<Target> {
        let target = self.target()?;
        if self.context()?.expected_architecture != target.architecture {
            return Err(Error::blocked("unexpected recorded guest architecture"));
        }
        Ok(target)
    }

    pub fn target(&self) -> Result<Target> {
        if (self.platform == Platform::Linux) != self.linux_x64.is_some() {
            return Err(Error::blocked(
                "invalid recorded Linux translation selection",
            ));
        }
        let target =
            Target::validated(self.platform, self.hypervisor, self.execution_host.clone())?;
        target.check_translation(self.linux_x64 == Some(true))?;
        Ok(target)
    }

    #[cfg(test)]
    fn test_context() -> RunContext {
        RunContext {
            started_at: crate::now(),
            expected_architecture: "arm64".into(),
            ssh_user: "admin".into(),
            ssh_authentication: "public-key-only".into(),
            known_hosts: "/tmp/results/fixture/known_hosts".into(),
            remote_shell: RemoteShell::Posix,
            template_name: "test".into(),
            template_manifest: "/tmp/template-manifest.json".into(),
            runner_lease_seconds: 900,
            repo: "/tmp/test".into(),
            repo_slug: "test".into(),
            origin: String::new(),
            revision: "fixture".into(),
            dirty: false,
            secret_scope: "test".into(),
            ui_driver: "peekaboo".into(),
        }
    }

    #[cfg(test)]
    pub fn for_test() -> Self {
        let target = Target::validated(Platform::Macos, Backend::Tart, "local".into()).unwrap();
        Self::created(
            "fixture",
            &target,
            false,
            "/tmp/results/fixture".into(),
            Self::test_context(),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_command_can_promote_a_different_state_format() {
        let current = json!(RunState::for_test());
        assert_eq!(current["state_schema"], 2);
        assert!(current.get("identity_schema").is_none());
        assert!(current.get("recovery_only").is_none());
        for key in [
            "state_schema",
            "platform",
            "hypervisor",
            "execution_host",
            "launch_label",
        ] {
            let mut raw = current.clone();
            raw.as_object_mut().unwrap().remove(key);
            assert!(
                RunState::decode(raw, "fixture", Access::Cleanup).is_err(),
                "{key}"
            );
        }
        for (key, value) in [
            ("state_schema", json!(1)),
            ("state_schema", json!(3)),
            ("state_schema", json!("2")),
            ("state_schema", json!(2.0)),
            ("identity_schema", json!(2)),
            ("recovery_only", json!(false)),
            ("recovery_only", json!(true)),
        ] {
            let mut raw = current.clone();
            raw[key] = value;
            for access in [
                Access::Normal,
                Access::Guarded,
                Access::Cleanup,
                Access::OwnershipOnly,
            ] {
                assert!(
                    RunState::decode(raw.clone(), "fixture", access).is_err(),
                    "{raw}"
                );
            }
        }
    }

    #[test]
    fn translation_selection_is_explicit_and_exclusive_to_linux() {
        for (platform, backend, host) in [
            (Platform::Macos, Backend::Tart, "local"),
            (Platform::Linux, Backend::Tart, "local"),
            (Platform::Windows, Backend::Fusion, "local"),
            (Platform::Linux, Backend::Kvm, "worker"),
            (Platform::Windows, Backend::Kvm, "worker"),
        ] {
            let target = Target::validated(platform, backend, host.into()).unwrap();
            let mut state = RunState::created(
                "id",
                &target,
                false,
                "/tmp/id".into(),
                RunState::test_context(),
            );
            assert_eq!(state.target().unwrap(), target);
            assert_eq!(
                state.linux_x64,
                (platform == Platform::Linux).then_some(false)
            );
            state.linux_x64 = Some(true);
            assert_eq!(
                state.target().is_ok(),
                platform == Platform::Linux && backend == Backend::Tart
            );
            state.linux_x64 = None;
            assert_eq!(state.target().is_ok(), platform != Platform::Linux);
        }
    }

    #[test]
    fn incomplete_creation_context_never_grants_transport_access() {
        for missing in [
            "revision",
            "dirty",
            "ssh_user",
            "secret_scope",
            "runner_lease_seconds",
            "template_manifest",
        ] {
            let mut raw = json!(RunState::for_test());
            raw.as_object_mut().unwrap().remove(missing);
            assert!(RunState::decode(raw.clone(), "fixture", Access::Normal).is_err());
            let (recovered, access) =
                RunState::decode(raw.clone(), "fixture", Access::Cleanup).unwrap();
            assert_eq!(access, Access::OwnershipOnly);
            assert!(recovered.context().is_err());
            let saved = json!(recovered);
            assert!(saved.get(missing).is_none());
            assert_eq!(saved["known_hosts"], raw["known_hosts"]);
        }
    }

    #[test]
    fn malformed_endpoints_never_authorize_guest_access() {
        let mut raw = json!(RunState::for_test());
        for (key, value) in [
            ("ip", json!("localhost")),
            ("ip", json!("192.0.2.1:22")),
            ("ip", json!({"V4":[192,0,2,1]})),
            ("remote_shell", json!("powershell.exe")),
            ("remote_shell", json!("unknown")),
        ] {
            raw[key] = value.clone();
            assert!(RunState::decode(raw.clone(), "fixture", Access::Normal).is_err());
            let (recovered, access) =
                RunState::decode(raw.clone(), "fixture", Access::Cleanup).unwrap();
            assert_eq!(access, Access::OwnershipOnly);
            assert_eq!(recovered.extra[key], value);
            raw.as_object_mut().unwrap().remove(key);
        }
    }

    #[test]
    fn receipt_times_preserve_spelling_and_compare_instants() {
        let mut raw = json!(RunState::for_test());
        raw["started_at"] = json!("2026-01-01T04:30:12.123400+04:30");
        raw["collected_at"] = json!("2026-01-01T00:00:17.1234Z");
        let (state, _) = RunState::decode(raw.clone(), "fixture", Access::Normal).unwrap();
        let start = &state.context().unwrap().started_at;
        let end = state.collected_at.as_ref().unwrap();
        assert_eq!(end.seconds_since(start), Some(5));
        assert_eq!(start.seconds_since(end), None);
        assert_eq!(json!(state), raw);
        for key in [
            "started_at",
            "collect_start_at",
            "collected_at",
            "reported_at",
        ] {
            let mut damaged = raw.clone();
            damaged[key] = json!("2026-02-31T12:00:00Z");
            assert!(RunState::decode(damaged.clone(), "fixture", Access::Normal).is_err());
            let (recovered, access) =
                RunState::decode(damaged.clone(), "fixture", Access::Guarded).unwrap();
            assert_eq!(access, Access::OwnershipOnly);
            assert_eq!(recovered.extra[key], damaged[key]);
        }
    }

    #[test]
    fn receipts_require_named_fields_even_when_every_value_is_valid() {
        for (key, value) in [
            ("result_directory", json!(["12", "345"])),
            ("fusion_directory", json!(["12", "345"])),
            ("fusion_delete_directory", json!(["12", "345"])),
            ("application", json!(["idle"])),
            ("credentials", json!(["unused"])),
            ("video", json!(["requested"])),
            (
                "video",
                json!({"status":"recording","console":["1".repeat(32),123]}),
            ),
        ] {
            let mut raw = json!(RunState::for_test());
            raw[key] = value;
            assert!(
                RunState::decode(raw, "fixture", Access::Normal).is_err(),
                "{key}"
            );
        }
    }

    #[test]
    fn guarded_claims_cannot_gain_guest_access_during_teardown() {
        let mut raw = json!(RunState::for_test());
        raw["ip"] = json!("192.0.2.1");
        let (_, normal) = RunState::decode(raw.clone(), "fixture", Access::Guarded).unwrap();
        assert_eq!(normal, Access::Normal);

        raw["outcome"] = json!(42);
        assert!(RunState::decode(raw.clone(), "fixture", normal).is_err());
        let (mut damaged, restricted) = RunState::decode(raw, "fixture", Access::Guarded).unwrap();
        assert_eq!(restricted, Access::OwnershipOnly);
        assert!(damaged.ip.is_none());

        // Publishing BLOCKED incidentally repairs the only malformed field.
        // This command must still use the hypervisor alone for teardown.
        damaged.extra.remove("outcome");
        damaged.outcome = Some(Outcome::Blocked);
        let (after, _) = RunState::decode(json!(damaged), "fixture", restricted).unwrap();
        assert!(after.ip.is_none());
        assert_eq!(after.extra["ip"], "192.0.2.1");
    }
}
