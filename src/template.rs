//! Template provisioning has its own staging, locks and recovery protocol.
//! Hand it the validated options without creating a functional run.
use std::{os::unix::process::CommandExt, process::Command};

use clap::{Args, ValueEnum};

use crate::{Backend, Config, Error, Platform, Result, kvm};

#[derive(Clone, Copy, PartialEq, ValueEnum)]
enum Action {
    Prepare,
    Verify,
}

#[derive(Args)]
pub struct Options {
    action: Action,
    #[arg(long, default_value = "macos")]
    platform: Platform,
    #[arg(long)]
    linux_x64: bool,
    #[arg(long, conflicts_with = "refresh")]
    replace: bool,
    /// Re-prove the existing Windows snapshot without replacing the image
    #[arg(long)]
    refresh: bool,
    /// Retain the interrupted Linux staging image and begin a fresh build
    #[arg(long)]
    fresh_staging: bool,
}

pub fn execute(cfg: &Config, options: Options) -> Result<()> {
    let Options {
        action,
        platform,
        linux_x64,
        replace,
        refresh,
        fresh_staging,
    } = options;
    if refresh && (platform, action) != (Platform::Windows, Action::Verify) {
        return Err(Error::usage(
            "--refresh requires template verify --platform windows",
        ));
    }
    if linux_x64 && platform != Platform::Linux {
        return Err(Error::usage("--linux-x64 requires --platform linux"));
    }
    if fresh_staging && (platform, action) != (Platform::Linux, Action::Prepare) {
        return Err(Error::usage(
            "--fresh-staging requires template prepare --platform linux",
        ));
    }
    let action = match action {
        Action::Prepare => "prepare",
        Action::Verify => "verify",
    };
    let target = cfg.target(platform)?;
    target.check_translation(linux_x64)?;
    if target.backend == Backend::Kvm {
        if refresh || fresh_staging {
            return Err(Error::blocked(
                "KVM templates support only verification or explicit replacement",
            ));
        }
        crate::signals::install()?;
        return kvm::template(cfg, platform, &target.host, action, replace);
    }
    if platform == Platform::Windows {
        cfg.validate_state_root()?;
    }
    let path = match platform {
        Platform::Macos => "bin/bootstrap-template",
        Platform::Windows => "libexec/template/windows/bootstrap-template.zsh",
        Platform::Linux => "libexec/template/linux/bootstrap-template.zsh",
    };
    let mut command = Command::new(cfg.home.join(path));
    command
        .env("MACLAB_HOME", &cfg.home)
        .env("MACLAB_STATE_DIR", &cfg.state_input)
        .arg(action);
    if platform == Platform::Linux {
        command
            .env("MACLAB_SELECTED_LINUX_X64", linux_x64.to_string())
            .env("MACLAB_SSH_KEY", &cfg.ssh_key)
            .env("MACLAB_SSH_BIN", &cfg.ssh_bin)
            .env("MACLAB_SCP_BIN", &cfg.scp_bin)
            .env("MACLAB_LAUNCHCTL_BIN", &cfg.launchctl)
            .env("MACLAB_VM_TIMEOUT_SECONDS", cfg.vm_timeout()?.to_string())
            .env("MACLAB_SSH_TIMEOUT_SECONDS", cfg.ssh_timeout()?.to_string())
            .args([replace.to_string(), fresh_staging.to_string()]);
    } else {
        command.args(["--platform", platform.as_str()]);
        if replace {
            command.arg("--replace");
        }
        if refresh {
            command.arg("--refresh");
        }
    }
    Err(command.exec().into())
}
