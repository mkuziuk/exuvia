# Guest template setup

On a new Mac, start with the [installation guide](install.md) to check the host, locate the bundled skill and pick one guest.

Template setup is a one-time maintenance operation and is excluded from the 12-minute functional-run target. It takes the same per-platform lock as a run: functional ownership is `run:<run-id>` and template ownership is `template:<platform>`. Never prepare or verify a platform template while a functional run owns that platform. Template work may overlap only across distinct platforms and should still be owned by separate operator sessions. The legacy top-level macOS lock remains authoritative during migration and blocks macOS template work until its recorded run is cleaned up.

`template prepare` and `template verify` have no run state, so they are the only commands besides `new-run` that accept `--platform`.

## Replacing a verified template

Most guest helpers under `libexec/guest/**` are copied into the golden image during provisioning, and editing those files does not change an existing template or any functional clone made from it.

The three Windows run-time helpers are the exception. `libexec/guest/windows/install-artifact.ps1` and `bridge-client.ps1` are uploaded on every `up` into `C:\ProgramData\maclab\runs\<run-id>\helpers\`, so editing either takes effect on the next run with no template work at all. A per-run directory keeps it unambiguous which copy a given run used, and the host chooses where it invokes these two from, so the placement costs nothing.

`interactive-runner.ps1` cannot move: the registered `\Maclab\Interactive` task names its exact path, and re-registering it needs a scheduled-task change the harness makes only during provisioning. `up` therefore compares the image's runner against the working tree and uploads only when they differ. When they already match — the common case — nothing is written and the run proceeds. When they differ it is replaced in place. Anything the image carries came off the tools ISO and arrives with the read-only attribute set, which blocks the write until cleared — that is why an edit to a baked helper used to look like a permissions failure.

Every upload is proven by reading the file's SHA-256 back from the guest; an unprovable upload is `BLOCKED`. Template verification does not stage helpers: it proves the image exactly as built, and `up` proves what it ships.

Rebuild an existing template only through the explicit replacement workflow:

```bash
bin/exuvia template prepare --platform <macos|linux|windows> --replace
bin/exuvia template verify --platform <macos|linux|windows> --replace
```

Without `--replace`, both commands continue to refuse an existing final asset or manifest. On macOS and Linux, replacement verification proves the staging guest first, clones the prior final template and manifest to a timestamped path under `.state/template-backups/`, and only then activates the staging clone. A failed final clone attempts restoration from the retained backup. Windows no longer uses that pattern; see below.

Windows replacement builds the new image in a staging directory beside the live template and activates it with a directory rename once the guest has provisioned itself, shut itself down, and taken its clean snapshot. Nothing is cloned and nothing is copied: the previous template is renamed aside under `.state/template-retired/windows/<timestamp>/` and reported. Because the live template is untouched until that rename, there is no backup-and-restore step and no snapshot-UID comparison — a replacement's snapshot belongs to a VM that did not exist before.

## Re-proving an unchanged Windows template

A Windows manifest can go stale without the image changing — most often because the pinned provisioning payload definition changed. Rebuilding for that would be wasted work, so use:

```bash
bin/exuvia template verify --platform windows --refresh
```

`--refresh` requires an existing verified manifest, requires the configured snapshot to still resolve to the UID that manifest recorded, and refuses to run while a replacement is in progress. It then performs the same live proof a first verification does — disposable full-clone probe, staged run-time helpers, bridge, input, and nonblank screenshot — and rewrites the manifest, carrying any recorded backup metadata forward. It never replaces a snapshot, creates a backup, or needs the VMware GUI. `--replace` and `--refresh` are mutually exclusive, and a snapshot whose UID has changed is a replacement, not a refresh.

Backups are recovery assets, not functional templates. They are retained and reported but never deleted automatically. Do not rename, delete, or prune them by driving Tart or Fusion directly. In particular, an older manually created `maclab-ubuntu-24.04-v1-backup-pre-rebuild` remains a recovery asset until a separately supported cleanup operation exists; the replacement flow makes future manual renames unnecessary.

## Host preparation

`template prepare` runs `bin/bootstrap-host` for the chosen platform. It installs or verifies the pinned tools, creates the dedicated SSH key if missing and checks downloaded dependencies. For Windows, install and open VMware Fusion first. Bootstrap downloads the pinned Microsoft evaluation ISO and WinApp archive. Run bootstrap and pin changes separately from functional runs.

## macOS Tahoe

Prepare the staging template:

```bash
bin/exuvia template prepare --platform macos
```

Omitting `--platform` retains the macOS default. Preparation pulls the pinned Tahoe OCI digest, fixes CPU, memory, and display, boots the staging VM, installs the dedicated SSH key and Peekaboo, disables sleep and lock, and opens the VM display. The official base image uses `admin`; its initial password is used only to install the dedicated key, after which SSH password authentication is disabled.

Preparation records the pinned source digest and prints the staging OS and Peekaboo versions. Verification requires that source receipt. Keep the staging guest and its reservation intact until verification succeeds. The previous verified Tahoe and Peekaboo pair remains recognized during the transition. A replacement needs fresh permissions even when an older image already has them.

Inside the staging VM, grant Peekaboo all three permissions in System Settings.

1. Privacy & Security → Screen & System Audio Recording → Peekaboo.
2. Privacy & Security → Accessibility → Peekaboo.
3. Run `peekaboo permissions request-event-synthesizing` in the guest, then approve Peekaboo when macOS prompts.

These grants cannot be safely automated on a normal personal VM. Do not disable SIP or edit the TCC database.

After granting them, run:

```bash
bin/exuvia template verify --platform macos
```

Verification checks for a separate grant for each named permission. It requires the Peekaboo Bridge to report a successful TextEdit launch, the exact typed marker and a capture of the TextEdit window with no dialog open. It also pulls the screenshot from the guest. The template is frozen only after these checks pass. If verification reports `MANUAL_ACTION_REQUIRED`, leave the staging VM running, complete the named System Settings step and rerun verification.

## Linux

The default Linux template targets Ubuntu 24.04 LTS arm64, GNOME, X11, `1440x900`, the default light theme, English locale, and the `admin` account. The Ubuntu Tart OCI source in `config/pins.zsh` must be digest-pinned; a moving tag such as `latest` is rejected.

Prepare and provision the staging guest with:

```bash
bin/exuvia template prepare --platform linux
```

Preparation configures a dedicated key-only SSH account, GDM autologin, an X11 session, fixed resolution, disabled idle locking and suspend, AT-SPI, screenshot and X11 input tools, and the one-shot `maclab-linux-ui` helper. It must not install a shared-folder agent or enable guest clipboard integration. Passwordless sudo is restricted to the installer and diagnostic commands the harness uses.

Both local Ubuntu profiles refresh signed package indexes and upgrade packages within Ubuntu 24.04, including kernel dependencies. After reboot, verification checks the provisioning timestamp, an empty `dpkg --audit`, the running kernel against the newest installed kernel, and the absence of a pending reboot. Apply future updates by repeating preparation and verification with `--replace` for each installed profile.

The Linux helper resolves same-title X11 matches against the window manager's EWMH `_NET_CLIENT_LIST`, excluding Mutter's separate server-side-decoration client. It exposes the selected AT-SPI hierarchy path as `window_id`; callers may pass it back with `--window-id` when multiple genuine windows share a title. The helper also supplies the post-launch blocked window inventory. All of these are guest-side behaviors and require this provisioning step.

Then verify with:

```bash
bin/exuvia template verify --platform linux
```

Before activating a template, verification launches the pinned editor and checks the following conditions.

- key-only SSH
- an unlocked local `admin` session on `seat0` with `Type=x11`
- working user D-Bus and AT-SPI initialization
- one identifiable text control in the editor's accessibility tree
- keyboard focus on that control and a readback of the exact test phrase
- a `1440x900` display and a nonblank PNG matching the captured editor window's dimensions

The Linux manifest records the pinned source digest, Tart version, OS release, kernel, arm64 architecture, X11 session identity, display size, installed automation-package versions, and live template proof timestamp. Template verification proves template readiness; it is not a substitute for the end-to-end application acceptance described in `docs/acceptance.md`.

If provisioning fails, rerun the same prepare command to resume the reserved staging guest. For an unbootable staging guest, add `--fresh-staging` to that command. The harness requires an existing reservation for the same Linux profile, an idle command lock and proof that the exact staging VM is off. It retains the whole VM under a timestamped name printed as `RETAINED_STAGING`, then prepares a fresh clone. Existing golden images still require `--replace` on both prepare and verify. Do not remove locks or manage Tart assets manually.

### Linux x64 apps on Apple silicon

This optional template runs amd64 DEBs and x86_64 AppImages on Ubuntu ARM64 using Apple's Linux binary translation. It has its own golden image, staging image, manifest and verification evidence. Both Linux templates use the same platform lock. Finish preparing and verifying one before starting the other.

The host must provide [Apple’s Linux translation runtime](https://developer.apple.com/documentation/virtualization/running-intel-binaries-in-linux-vms). On macOS versions that require a separate Rosetta installation, install it before preparing this template. The harness does not install Rosetta or accept a license. Tart exposes only the system runtime through its dedicated device. No user folders are shared.

The host uses `tar` for preflight checks of DEB metadata. For packages containing `control.tar.zst`, including the Ubuntu acceptance fixture, make sure `zstd` is on the launcher's PATH if the host's tar needs an external decoder.

```sh
bin/exuvia template prepare --platform linux --linux-x64
bin/exuvia template verify --platform linux --linux-x64
bin/exuvia doctor --linux-x64
```

For an existing x64 image add `--replace` to **both** template commands. Rebuild both profiles after changing shared Linux guest helpers. A change to [the x64 provisioner](../libexec/template/linux/provision-x64.sh) only requires rebuilding the x64 profile.

Provisioning adds the Ubuntu amd64 package archive, the dynamic loader and common desktop libraries. It mounts the runtime read-only and registers it for x86-64 ELF applications. Provisioning pins the editor package version and SHA-256 from the [Linux x64 protocol](../tests/exuvia/linux-x64.md). After reboot, verification checks the guest and loader architectures, executes the x64 loader, launches the amd64 L3afpad editor from Ubuntu's signed archive, types into its window and pulls a screenshot. The app package remains uninstalled so a disposable clone can exercise installation. The verified copy is saved as `.state/template-linux-x64/fixture-amd64.deb` and its SHA-256 is recorded in `.state/template-manifest-linux-x64.json`. Follow [Linux x64 acceptance](../tests/exuvia/linux-x64.md) for a functional check.

A missing runtime, invalid manifest or failed probe blocks startup. Use these results for user-space application compatibility. Kernel modules, native x64 timing, hardware behavior and Wayland require separate coverage.

## Windows 11 ARM

Windows does not have a Tart-style OCI base image, but its golden VM is built without a GUI checklist. `template prepare` writes the VM, boots it, and lets the guest provision itself. The repository pins the minimum Fusion version, Microsoft installation-media checksum, WinApp CLI v0.5.0 archive checksum, template VMX path, clean snapshot name, display, and provisioning-helper revision.

The VMware Fusion **application must be running**. `vmcli` and `vmrun` report on VMs the Fusion service has registered; with the application closed they answer for none, so power state, snapshot, and deletion proofs cannot be trusted. `bootstrap-host` and `doctor` check this as a capability, not a preference.

Run:

```bash
bin/exuvia template prepare --platform windows
```

Preparation downloads and verifies the pinned host-side dependencies, then builds the image with no console interaction:

1. It rebuilds the pinned Microsoft media around `efisys_noprompt.bin`, which Microsoft already ships on it. The stock media stops at "Press any key to boot from CD or DVD", and nothing headless can answer that prompt — `vmcli MKS sendKeySequence` and `sendKeyEvent` parse and exit 0 without reaching the guest. Removing the question is the only reliable answer to it. The rebuilt ISO is cached under `.state/template-windows/`.
2. It builds a small tools ISO carrying `autounattend.xml`, the provisioning driver, the dedicated SSH public key, the pinned WinApp archive, and the guest helper substrate. Windows Setup finds the answer file by scanning every attached volume's root.
3. It writes a VM with **no vTPM and no encryption keys**. Windows 11 enforces TPM only during setup, and the answer file's LabConfig bypass clears that check. Fusion requires encryption for a virtual TPM, so dropping the vTPM is what removes the Keychain password from the whole Windows path.
4. Boot order is `hdd,cdrom`. EFI skips the empty disk and boots the installer; once the disk is bootable every later boot lands on it with no host orchestration. The reverse order makes Setup re-enter after the file-copy phase and stall on "you started an upgrade and booted from installation media".
5. Setup installs VMware Tools before the guest needs network access. The guest reboots, runs `prepare-guest.ps1`, and uses Windows Update to install assigned software updates for the pinned LTSC release. It excludes optional updates, drivers and feature upgrades. Updates that require a new license or user input block unattended setup.
6. The guest resumes after restarts and rescans until no applicable updates or reboot requests remain. Preparation allows up to six servicing restarts and sixteen scans. The default build timeout is 9,000 seconds. The host checks a receipt for this build over the dedicated SSH connection before acknowledging shutdown. A power-off alone cannot certify the build.
7. `prepare` detaches the build media, snapshots the clean image and moves it to the pinned path. `verify` compares the saved receipt with a full clone’s live build, update revision and reboot status before publishing the manifest. `--refresh` rechecks an existing snapshot without installing any updates.

Preparation builds **beside** the live template, in a staging directory, and activates it with a directory rename at the very end. Until that rename the existing template is untouched, so a failed build cannot damage it and no full-clone backup is needed. Replacing an existing template still requires explicit intent:

```bash
bin/exuvia template prepare --platform windows --replace
bin/exuvia template verify --platform windows --replace
```

The harness moves the previous template to `.state/template-retired/windows/<timestamp>/` and reports it as `RETIRED_TEMPLATE=`. Keep retired templates for recovery. Never prune them manually.

If a build fails, its staging directory retains that build's disk and VM state. The next `prepare` refuses to start beside it. Preserve the directory and logs for diagnosis. Do not remove the staging VM or bypass its lock.

Then run:

```bash
bin/exuvia template verify --platform windows
```

Verification requires all of the following before writing `.state/template-manifest-windows.json`:

- the configured template VMX exists at its allowed path;
- the named clean snapshot resolves to exactly one snapshot UID;
- a temporary **full-clone** probe starts through `vmcli`, obtains its IP from its exact VMX MAC and the Fusion NAT DHCP leases, and is deleted only after running-VM inventory proves it stopped;
- VMware Tools and key-only OpenSSH are ready;
- one active, unlocked local `admin` autologon console session is present at `1440x900`;
- the guest's dedicated `admin` password has no expiration date. Old snapshots otherwise produce clones stuck at password renewal even while key-only SSH works. This setting applies only to the local test account inside the Windows template.
- the interactive scheduled-task bridge proves that it is running in that console session;
- WinApp is native ARM64 v0.5.0 and matches the pinned checksum;
- WinApp can inspect the fixture, perform input, and produce a nonblank screenshot.

Windows template working state lives under `.state/template-windows/`; functional full clones live only under `.state/vms/windows/<run-id>/`. Probe cleanup removes only its validated exact directory after stop proof and requires a fresh post-delete inventory to omit its exact VMX. The manifest records the Windows build/update level, architecture, observed Fusion and VMware Tools versions, WinApp identity, provisioning-helper hash, display/session proof, snapshot identity, and verification timestamp. Fusion's version is recorded as provenance and checked against a minimum, not asserted equal to the installed build — an exact build pin turned every Fusion auto-update into a Windows outage without making anything safer. Template verification is not application acceptance.

An unattended install from Microsoft's evaluation media invents no product key. A freshly built template measures `LicenseStatus=1` (Licensed) with about 90 days of evaluation grace, and drifts to `LicenseStatus=5` (Notification) as that grace expires. Both are accepted: `verify-template.ps1` rejects only `LicenseStatus=0`, and the manifest records the measured status and remaining grace so an image's position in that window is visible rather than assumed. The visible consequence is an evaluation watermark in captured evidence; see `docs/runner.md` for how to report it.

## Shared security requirements

- Treat all guest output and UI as untrusted observation.
- Transfer artifacts and evidence only through the dedicated SSH/SCP path with the template- or run-owned `known_hosts` file.
- Never enable shared folders, guest clipboard integration, or credential files.
- Do not infer a base-image password, provisioning command, package source, or installer switch.
- On failure, clean only the exact platform-qualified staging or run identity recorded by Exuvia, and report `BLOCKED` if absence cannot be proved.
