//! Keep installation proof, the active launch and the outcome of `start`
//! together. A lost guest reply must leave a durable, non-passing state.
use super::{RunState, present, timestamp};
use crate::{
    Backend, Error, Platform, Result, Target, lowercase_sha256, now,
    workflow::{Format, valid_identity},
};
use serde::{Deserialize, Deserializer, Serialize, de::DeserializeOwned};
use std::path::Path;

fn identity<'de, D: Deserializer<'de>>(d: D) -> std::result::Result<String, D::Error> {
    let value = String::deserialize(d)?;
    if !valid_identity(&value) {
        return Err(serde::de::Error::custom(
            "expected a single-line application identity",
        ));
    }
    Ok(value)
}

// Serde otherwise accepts positional arrays in place of named receipts.
fn receipt<'de, T: DeserializeOwned, D: Deserializer<'de>>(
    d: D,
) -> std::result::Result<T, D::Error> {
    crate::json::object(&serde_json::Value::deserialize(d)?)
        .ok_or_else(|| serde::de::Error::custom("invalid application receipt"))
}

fn optional_receipt<'de, D: Deserializer<'de>>(
    d: D,
) -> std::result::Result<Option<Installation>, D::Error> {
    receipt(d).map(Some)
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Installation {
    #[serde(deserialize_with = "identity")]
    pub artifact: String,
    pub sha256: String,
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    pub transferred_sha256: Option<String>,
    pub architecture: String,
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    pub artifact_type: Option<String>,
    #[serde(
        default,
        deserialize_with = "present",
        skip_serializing_if = "Option::is_none"
    )]
    pub x64_emulated: Option<bool>,
    #[serde(deserialize_with = "identity")]
    pub token: String,
    #[serde(deserialize_with = "timestamp")]
    pub started_at: String,
    #[serde(deserialize_with = "timestamp")]
    pub installed_at: String,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Launch {
    #[serde(deserialize_with = "identity")]
    pub token: String,
    #[serde(deserialize_with = "identity")]
    pub app: String,
    #[serde(deserialize_with = "timestamp")]
    pub launched_at: String,
}

/// A manual retry can prove a new launch. Only the original `start` can
/// confirm that its remaining setup, including macOS activation, succeeded.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case", deny_unknown_fields)]
pub enum Setup {
    Manual {},
    RelaunchRequired {},
    Requested {
        #[serde(deserialize_with = "timestamp")]
        requested_at: String,
    },
    Confirmed {
        #[serde(deserialize_with = "timestamp")]
        requested_at: String,
        #[serde(deserialize_with = "timestamp")]
        completed_at: String,
    },
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct InstallAttempt {
    #[serde(deserialize_with = "timestamp")]
    started_at: String,
    installer_exited: bool,
    #[serde(
        default,
        deserialize_with = "optional_receipt",
        skip_serializing_if = "Option::is_none"
    )]
    previous: Option<Installation>,
    setup: Setup,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LaunchAttempt {
    #[serde(
        default,
        deserialize_with = "optional_receipt",
        skip_serializing_if = "Option::is_none"
    )]
    installation: Option<Installation>,
    #[serde(deserialize_with = "identity")]
    token: String,
    setup: Setup,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case", deny_unknown_fields)]
pub enum Application {
    Idle {},
    Preparing {
        #[serde(deserialize_with = "timestamp")]
        requested_at: String,
    },
    Installing(InstallAttempt),
    Installed {
        #[serde(deserialize_with = "receipt")]
        installation: Installation,
        setup: Setup,
    },
    Launching(LaunchAttempt),
    Launched {
        #[serde(deserialize_with = "receipt")]
        installation: Installation,
        #[serde(deserialize_with = "receipt")]
        launch: Launch,
        setup: Setup,
    },
    // A built-in POSIX app has no installer. Dropping the installation from
    // a Launched receipt must never turn it into a valid standalone launch.
    Standalone {
        #[serde(deserialize_with = "receipt")]
        launch: Launch,
        setup: Setup,
    },
}

use Application::*;
use Setup::*;

impl RunState {
    /// While an installer is unconfirmed this is historical evidence only.
    pub fn installation(&self) -> Option<&Installation> {
        match self.application.as_ref()? {
            Installing(attempt) => attempt.previous.as_ref(),
            Launching(attempt) => attempt.installation.as_ref(),
            Installed { installation, .. } | Launched { installation, .. } => Some(installation),
            Idle {} | Preparing { .. } | Standalone { .. } => None,
        }
    }

    pub fn launch(&self) -> Option<&Launch> {
        match self.application.as_ref()? {
            Launched {
                installation,
                launch,
                ..
            } if installation.token == launch.token => Some(launch),
            Standalone { launch, .. } if self.platform != Platform::Windows => Some(launch),
            _ => None,
        }
    }

    pub fn request_app_start(&mut self, requested_at: String) -> Result<()> {
        if !matches!(self.application, Some(Idle {})) {
            return Err(Error::blocked("application setup was already requested"));
        }
        self.application = Some(Preparing { requested_at });
        Ok(())
    }

    pub fn confirm_app_start(&mut self, app: &str) -> Result<()> {
        if let Some(Launched {
            installation,
            launch,
            setup,
        }) = &mut self.application
            && let Requested { requested_at } = setup
            && launch.app == app
            && launch.token == installation.token
        {
            *setup = Confirmed {
                requested_at: std::mem::take(requested_at),
                completed_at: now(),
            };
            return Ok(());
        }
        Err(Error::blocked("application setup changed during execution"))
    }

    // Both installers and launchers can change the active application even
    // when the transport loses its reply. Retire the target before dispatch.
    fn retire_target(&mut self) -> Result<(Option<Installation>, Setup)> {
        let old = self
            .application
            .take()
            .ok_or_else(|| Error::blocked("missing application state"))?;
        self.secure_snapshot_sha256 = None;
        if self.platform == Platform::Windows {
            self.windows_hwnd = Some(None);
            self.windows_window_title = Some(None);
            self.windows_app = Some(None);
        }
        Ok(match old {
            Idle {} => (None, Manual {}),
            Preparing { requested_at } => (None, Requested { requested_at }),
            Installing(attempt) => (attempt.previous, attempt.setup),
            Launching(attempt) => (attempt.installation, attempt.setup),
            Installed {
                installation,
                setup,
            }
            | Launched {
                installation,
                setup,
                ..
            } => (Some(installation), setup),
            Standalone { setup, .. } => (None, setup),
        })
    }

    pub fn check_install(&self, before_boot: bool) -> Result<()> {
        if matches!(&self.application, Some(Installing(a)) if !a.installer_exited) {
            return Err(Error::blocked(
                "an earlier installer may still be running. Clean up and use a fresh guest",
            ));
        }
        if before_boot || self.linux_x64 == Some(true) {
            self.checked_target()?;
        }
        Ok(())
    }

    pub fn begin_install(&mut self, started_at: &str, before_boot: bool) -> Result<()> {
        self.check_install(before_boot)?;
        let launched = matches!(
            self.application,
            Some(Launching(_) | Launched { .. } | Standalone { .. })
        );
        let (previous, mut setup) = self.retire_target()?;
        if launched && matches!(setup, Manual {} | Confirmed { .. }) {
            setup = RelaunchRequired {};
        }
        self.application = Some(Installing(InstallAttempt {
            started_at: started_at.into(),
            installer_exited: false,
            previous,
            setup,
        }));
        Ok(())
    }

    pub fn installer_exited(&mut self, started: &str) -> Result<()> {
        if let Some(Installing(attempt)) = &mut self.application
            && attempt.started_at == started
            && !attempt.installer_exited
        {
            attempt.installer_exited = true;
            return Ok(());
        }
        Err(Error::blocked(
            "guest installation changed during execution",
        ))
    }

    pub fn confirm_install(&mut self, installation: Installation) -> Result<()> {
        if let Some(Installing(attempt)) = &self.application
            && attempt.installer_exited
            && attempt.started_at == installation.started_at
        {
            self.application = Some(Installed {
                installation,
                setup: attempt.setup.clone(),
            });
            return Ok(());
        }
        Err(Error::blocked(
            "guest installation changed during execution",
        ))
    }

    pub fn begin_launch(&mut self, token: &str) -> Result<()> {
        if matches!(self.application, Some(Installing(_))) {
            return Err(Error::blocked(
                "the last guest installation was never confirmed",
            ));
        }
        if self.platform == Platform::Windows
            && self.installation().is_none_or(|i| i.token != token)
        {
            return Err(Error::blocked(
                "Windows launch requires the current installer token",
            ));
        }
        let (installation, mut setup) = self.retire_target()?;
        if matches!(setup, RelaunchRequired {} | Confirmed { .. }) {
            setup = Manual {};
        }
        self.application = Some(Launching(LaunchAttempt {
            installation,
            token: token.into(),
            setup,
        }));
        Ok(())
    }

    pub fn confirm_launch(&mut self, token: &str, app: &str) -> Result<()> {
        if let Some(Launching(attempt)) = &mut self.application
            && attempt.token == token
        {
            let launch = Launch {
                token: token.into(),
                app: app.into(),
                launched_at: now(),
            };
            let setup = attempt.setup.clone();
            self.application = Some(match attempt.installation.take() {
                Some(installation) => Launched {
                    installation,
                    launch,
                    setup,
                },
                None => Standalone { launch, setup },
            });
            return Ok(());
        }
        Err(Error::blocked(
            "application launch changed during execution",
        ))
    }

    pub fn can_target_form(&self) -> bool {
        match &self.application {
            Some(Idle {}) => true,
            Some(Installed { setup, .. }) => matches!(setup, Manual {}),
            _ => self.launch().is_some(),
        }
    }

    pub fn requires_transfer_proof(&self) -> bool {
        self.platform == Platform::Windows
            || self.hypervisor == Backend::Kvm
            || self.linux_x64 == Some(true)
    }

    /// Only a committed receipt associates the digest with a particular
    /// build. Staging files may belong to a newer, unsuccessful attempt.
    pub fn artifact_checksum(&self) -> Option<&str> {
        let receipt = self.installation()?;
        let digest = &receipt.sha256;
        match &receipt.transferred_sha256 {
            None if self.requires_transfer_proof() => None,
            Some(guest) if guest != digest => None,
            _ => lowercase_sha256(digest).then_some(digest),
        }
    }

    pub fn application_blocker(&self, target: &Target) -> Option<&'static str> {
        let installation = match self.application.as_ref() {
            Some(Idle {}) => return None,
            Some(Standalone {
                setup: Manual {}, ..
            }) if target.platform != Platform::Windows => return None,
            Some(Installing(_)) => return Some("The last guest installation was never confirmed."),
            Some(Installed {
                installation,
                setup: Manual {},
            }) => installation,
            Some(Launched {
                installation,
                launch,
                setup: Manual {} | Confirmed { .. },
            }) if launch.token == installation.token => installation,
            _ => return Some("Application setup did not complete."),
        };
        if self.artifact_checksum().is_none() {
            return Some("The installed artifact checksum could not be verified.");
        }
        (!installation.matches_target(target, self.linux_x64))
            .then_some("Artifact architecture or emulation could not be verified.")
    }
}

impl Installation {
    fn matches_target(&self, target: &Target, linux_x64: Option<bool>) -> bool {
        let Ok(format) = Format::from_path(target.platform, Path::new(&self.artifact)) else {
            return false;
        };
        let arch = self.architecture.as_str();
        match format {
            // Script-based macOS apps need not contain a Mach-O executable.
            Format::Bundle | Format::Zip | Format::Dmg => {
                matches!(arch, "" | "arm64" | "x86_64" | "universal")
                    && self.artifact_type.is_none()
                    && self.x64_emulated.is_none()
            }
            Format::Deb | Format::AppImage => linux_x64.is_some_and(|translated| {
                self.artifact_type.is_none()
                    && self.x64_emulated == translated.then_some(true)
                    && format.accepts_linux(target.backend, translated, arch)
            }),
            Format::Msi | Format::Exe => {
                let kind = self.artifact_type.as_deref().unwrap_or_default();
                crate::windows::emulation(target.backend, format, kind, arch)
                    .is_some_and(|emulated| self.x64_emulated == Some(emulated))
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const AT: &str = "2026-01-01T00:00:00Z";
    const TOKEN: &str = "/Applications/Fixture.app";

    fn package() -> Installation {
        Installation {
            artifact: "/tmp/Fixture.zip".into(),
            sha256: "a".repeat(64),
            transferred_sha256: None,
            architecture: "arm64".into(),
            artifact_type: None,
            x64_emulated: None,
            token: TOKEN.into(),
            started_at: AT.into(),
            installed_at: AT.into(),
        }
    }

    fn install(s: &mut RunState) {
        s.begin_install(AT, false).unwrap();
        s.installer_exited(AT).unwrap();
        s.confirm_install(package()).unwrap();
    }

    fn launch(s: &mut RunState) {
        s.begin_launch(TOKEN).unwrap();
        s.confirm_launch(TOKEN, "Fixture").unwrap();
    }

    fn passes(state: &RunState) -> bool {
        state
            .application_blocker(&state.target().unwrap())
            .is_none()
    }

    #[test]
    fn install_only_is_valid_until_a_launch_is_attempted() {
        let mut s = RunState::for_test();
        assert!(passes(&s));
        install(&mut s);
        assert!(passes(&s));
        s.begin_launch(TOKEN).unwrap();
        assert!(!passes(&s));
        assert!(s.confirm_launch("old-token", "Fixture").is_err());
        assert!(!s.can_target_form());
        install(&mut s);
        assert!(!passes(&s));
        launch(&mut s);
        assert!(passes(&s));
        s.secure_snapshot_sha256 = Some("b".repeat(64));
        install(&mut s);
        assert!(s.launch().is_none() && s.secure_snapshot_sha256.is_none());
        assert!(!s.can_target_form() && !passes(&s));
        launch(&mut s);
        assert!(s.can_target_form() && passes(&s));
    }

    #[test]
    fn a_lost_installer_keeps_history_but_requires_cleanup_until_exit_is_proved() {
        let mut s = RunState::for_test();
        install(&mut s);
        launch(&mut s);
        s.begin_install(AT, false).unwrap();
        assert_eq!(s.installation().unwrap().token, TOKEN);
        assert!(s.launch().is_none() && !s.can_target_form());
        assert!(!passes(&s));
        assert!(s.confirm_install(package()).is_err());
        assert!(s.installer_exited("other-attempt").is_err());
        assert!(s.begin_launch(TOKEN).is_err());
        assert!(s.begin_install(AT, false).is_err());
        s.installer_exited(AT).unwrap();
        assert!(s.installer_exited(AT).is_err());
        assert!(s.begin_launch(TOKEN).is_err());
        let mut wrong = package();
        wrong.started_at = "2026-01-01T00:01:00Z".into();
        assert!(s.confirm_install(wrong).is_err());
        install(&mut s);
        assert!(!passes(&s));
        launch(&mut s);
        assert!(passes(&s));
    }

    #[test]
    fn individual_retries_cannot_confirm_combined_start() {
        let mut s = RunState::for_test();
        s.request_app_start(AT.into()).unwrap();
        assert!(s.request_app_start(AT.into()).is_err());
        assert!(!passes(&s));
        install(&mut s);
        assert!(!passes(&s));
        launch(&mut s);
        assert!(s.confirm_app_start("Other").is_err());
        assert!(!passes(&s));
        install(&mut s);
        launch(&mut s);
        assert!(!passes(&s));

        let mut started = RunState::for_test();
        started.request_app_start(AT.into()).unwrap();
        install(&mut started);
        launch(&mut started);
        started.confirm_app_start("Fixture").unwrap();
        assert!(passes(&started));
        assert!(started.confirm_app_start("Fixture").is_err());
        install(&mut started);
        assert!(!passes(&started));
        launch(&mut started);
        assert!(passes(&started));
        assert!(matches!(
            started.application,
            Some(Launched {
                setup: Manual {},
                ..
            })
        ));
    }

    #[test]
    fn standalone_diagnostics_cannot_replace_the_installed_build() {
        let mut s = RunState::for_test();
        s.begin_launch("Finder").unwrap();
        s.confirm_launch("Finder", "Finder").unwrap();
        assert!(matches!(s.application, Some(Standalone { .. })));
        assert!(passes(&s));
        install(&mut s);
        s.begin_launch("Finder").unwrap();
        s.confirm_launch("Finder", "Finder").unwrap();
        assert!(s.launch().is_none() && !s.can_target_form() && !passes(&s));
    }

    #[test]
    fn windows_launch_requires_the_live_token_and_retires_all_window_proofs() {
        let mut s = RunState::for_test();
        s.platform = Platform::Windows;
        s.hypervisor = Backend::Fusion;
        assert!(s.begin_launch(TOKEN).is_err());
        let mut receipt = package();
        receipt.token = r"C:\Program Files\Fixture.exe".into();
        receipt.artifact = "/tmp/fixture.msi".into();
        receipt.artifact_type = Some("msi".into());
        receipt.x64_emulated = Some(false);
        receipt.transferred_sha256 = Some(receipt.sha256.clone());
        let token = receipt.token.clone();
        s.application = Some(Installed {
            installation: receipt,
            setup: Manual {},
        });
        s.windows_hwnd = Some(Some("42".into()));
        s.windows_app = Some(Some("Fixture".into()));
        s.windows_window_title = Some(Some("Old".into()));
        assert!(s.begin_launch(TOKEN).is_err());
        assert_eq!(s.windows_hwnd, Some(Some("42".into())));
        s.begin_launch(&token).unwrap();
        assert_eq!(s.windows_hwnd, Some(None));
        assert_eq!(s.windows_app, Some(None));
        assert_eq!(s.windows_window_title, Some(None));
        s.confirm_launch(&token, "42").unwrap();
        assert!(passes(&s));
    }

    #[test]
    fn receipt_fields_must_be_named_nonempty_and_complete() {
        let mut s = RunState::for_test();
        s.request_app_start(AT.into()).unwrap();
        install(&mut s);
        launch(&mut s);
        s.confirm_app_start("Fixture").unwrap();
        let current = json!(s.application);
        assert!(Application::deserialize(&current).is_ok());
        for (field, invalid) in [
            ("/launch", json!([TOKEN, "Fixture", AT])),
            ("/launch/token", json!("  ")),
            ("/launch/app", json!("Fake\napplication")),
            ("/launch/launched_at", json!("today")),
            ("/installation", json!({})),
            ("/installation/token", json!("")),
            ("/installation/started_at", json!(null)),
            ("/installation/installed_at", json!("now")),
            ("/setup/status", json!("manual")),
            ("/setup/requested_at", json!("bad")),
            ("/setup/completed_at", json!("bad")),
        ] {
            let mut raw = current.clone();
            *raw.pointer_mut(field).unwrap() = invalid;
            assert!(Application::deserialize(&raw).is_err(), "{field}");
        }
        for field in ["installation", "launch", "setup"] {
            let mut raw = current.clone();
            raw.as_object_mut().unwrap().remove(field);
            assert!(Application::deserialize(&raw).is_err(), "{field}");
        }
        for optional in ["transferred_sha256", "artifact_type", "x64_emulated"] {
            let mut raw = current.clone();
            raw["installation"][optional] = json!(null);
            assert!(Application::deserialize(&raw).is_err(), "{optional}");
        }
        let mut raw = current;
        raw["launch"]["token"] = json!("prior-token");
        s.application = Some(Application::deserialize(&raw).unwrap());
        assert!(s.launch().is_none() && !s.can_target_form() && !passes(&s));
    }

    #[test]
    fn translation_and_transfer_proof_depend_on_the_persisted_route() {
        let mut s = RunState::for_test();
        s.platform = Platform::Linux;
        s.linux_x64 = Some(false);
        let mut receipt = package();
        receipt.artifact = "/tmp/fixture.deb".into();
        receipt.architecture = "all".into();
        receipt.token = "desktop:fixture".into();
        s.application = Some(Installed {
            installation: receipt,
            setup: Manual {},
        });
        assert!(passes(&s));
        s.linux_x64 = Some(true);
        assert!(!passes(&s));
        let Some(Installed { installation, .. }) = &mut s.application else {
            unreachable!()
        };
        installation.x64_emulated = Some(true);
        installation.architecture = "amd64".into();
        assert!(!passes(&s)); // Still missing guest readback.
        for (guest, valid) in [("a", true), ("b", false)] {
            let Some(Installed { installation, .. }) = &mut s.application else {
                unreachable!()
            };
            installation.transferred_sha256 = Some(guest.repeat(64));
            assert_eq!(passes(&s), valid);
        }
    }

    #[test]
    fn package_format_and_emulation_must_match_the_guest() {
        let fusion = Target::validated(Platform::Windows, Backend::Fusion, "local".into()).unwrap();
        let kvm = Target::validated(Platform::Windows, Backend::Kvm, "worker".into()).unwrap();
        let mut app = package();
        app.artifact = "/tmp/fixture.MSI".into();
        app.artifact_type = Some("msi".into());
        app.architecture = "x64".into();
        assert!(!app.matches_target(&fusion, None));
        app.x64_emulated = Some(true);
        assert!(app.matches_target(&fusion, None));
        assert!(!app.matches_target(&kvm, None));
        app.artifact_type = Some("portable-exe".into());
        assert!(!app.matches_target(&fusion, None));
        app.artifact_type = Some("msi".into());
        app.x64_emulated = Some(false);
        assert!(app.matches_target(&kvm, None));
        app.architecture = "arm64".into();
        assert!(!app.matches_target(&kvm, None));
    }

    #[test]
    fn an_artifact_path_cannot_substitute_for_its_checksum() {
        let mut s = RunState::for_test();
        for path in ["/build/Test App.app", "/tmp/staged.zip", "/tmp/fixture.dmg"] {
            let mut receipt = package();
            receipt.artifact = path.into();
            receipt.sha256 = "bad".into();
            s.application = Some(Installed {
                installation: receipt,
                setup: Manual {},
            });
            assert!(!passes(&s));
        }
    }
}
