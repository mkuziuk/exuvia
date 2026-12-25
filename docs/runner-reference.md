# Platform diagnostics and lifecycle details

## Ownership and concurrency

One executor session owns one run through cleanup. Use separate sessions sequentially. The harness prevents concurrent ownership of the same platform. Both Linux modes share the Linux platform lock, including during template maintenance.

The Rust controller holds an exclusive lock on the run directory during each modifying command. A competing command for that ID returns `BLOCKED`. Use `status` to read the last complete state while a command runs. Local clone and power commands inherit the lock. After the controller exits, a surviving child keeps it until the child exits. Retry cleanup after the command finishes. The platform reservation remains until the recorded adapter proves cleanup.

Tart inventory and Fusion power, snapshot and running-VM queries each use `EXUVIA_VM_TIMEOUT_SECONDS` (default 300). If a query times out during cleanup, the controller retains the reservation. Retry cleanup once the hypervisor responds, even if the clone files are already gone.

For an interrupted run, inspect `bin/exuvia status --run-id <id>` and use `bin/exuvia cleanup --run-id <id>` with the same checkout and state directory. Each record pins the results directory by device and inode at creation. A missing, replaced or redirected directory cannot supply evidence. Cleanup writes its proof in the run’s state directory in that case. A clone whose ownership cannot be proved keeps its reservation for investigation. Never remove an owner file or clone by hand.

Only `state_schema: 2` records with an explicit platform, execution host, hypervisor and exact guest identity can authorize operations. Every Linux record also requires a boolean `linux_x64`. Other platforms omit it. The read-only `status` command displays the saved JSON without establishing ownership. Finish [earlier runs](install.md#switching-from-an-earlier-controller) with the controller that created them.

A matching name, reservation or timestamp alone cannot prove ownership of a guest. For a local run in `created` or `deleted`, cleanup only checks for absence and leaves any matching VM untouched. If a current record has damaged diagnostic data, the controller can still delete a proved clone through its recorded adapter without granting guest access or a passing verdict.

For KVM, deploy the matching worker files from this checkout. The controller uses `.local/share/exuvia/bin/exuvia-runner` and `exuvia-tunnel` on the recorded host. The worker controls its shared slot, owner and lease. Deletion requires proof that the domain, QEMU process and disk are absent. When cleanup arrives before a delayed start, the worker must also confirm that the guest was never created and that the run ID is now reserved against that start. Leave the reservation in place if any proof is missing.

Local diagnostic probes can run concurrently. KVM probes run in sequence so they share the worker's lease correctly. SCP transfers and internal SSH commands without their own deadline use `EXUVIA_SSH_TIMEOUT_SECONDS` (default 300). A shorter enclosing timeout still applies. KVM worker startup and cleanup use `EXUVIA_VM_TIMEOUT_SECONDS` (default 300). A single unavailable guest utility can still leave useful diagnostics. Losing SSH, missing an archive transfer or exceeding the deadline blocks a passing report. `finish` still attempts teardown. A failed collection invalidates any earlier collection timestamp.

`start` records completion only after a verified installation, launch identity and final application confirmation. Interrupted setup cannot pass on a later `finish` or `report`. The report pairs the installed artifact with its recorded checksum, even after a subsequent staging attempt fails.

The installation receipt records the confirmed artifact and guest readback together. A pass requires the recorded platform, guest architecture, artifact architecture and emulation mode to agree. A readiness check that installed no artifact needs only its own proofs.

An individual launch retires the previous launch receipt before dispatch. If the command fails or its reply is lost, the run needs a confirmed launch before it can pass. Plain Peekaboo output is useful for diagnosis. Use `--json` to confirm the launch on macOS. On Windows, launch requires the exact token from the latest verified installation. Reinstalling also clears the active window. A window list alone cannot make an earlier instance eligible for input.

Each run owns its result directory, state file, VM identity, launch label and SSH `known_hosts` file. Never substitute a shared host-key file. A locked login Keychain may prompt or report `BLOCKED` independently in each session.

Functional runs write `run:<run-id>` and template maintenance writes `template:<platform>` in `active/<platform>/owner`. An untyped owner blocks that platform. An unscoped `active/owner` blocks macOS work. Neither authorizes cleanup. Linux template reservations also pin the exact profile in `active/linux/profile`.

Omitting `--platform` from `new-run` selects `macos`. Later functional commands use the selection in `state.json`. Never override it or infer a missing value.

Run IDs match `[A-Za-z0-9][A-Za-z0-9._-]{0,127}` and begin with an ASCII letter or digit. The controller preserves punctuation and checks these exact identities on every claim.

- macOS uses `exuvia-run-macos-<run-id>` and `com.exuvia.run.macos.<run-id>`.
- Linux uses `exuvia-run-linux-<run-id>` and `com.exuvia.run.linux.<run-id>`.
- Windows uses `exuvia-run-windows-<run-id>` and an empty launch label. Local Fusion clones use `.state/vms/windows/<run-id>/exuvia-run-windows-<run-id>.vmx`.

`new-run` atomically reserves the run directory and refuses a pre-existing result directory. If initialization fails, it removes only the exact run and result paths it created. A caller-supplied duplicate or generated collision has exactly one winner.

## Reading a run record

The controller records transitions under the run lock. Read the resulting JSON with `bin/exuvia status --run-id <id>`. Do not edit the file to recover an interrupted run.

| Field | What it proves |
| --- | --- |
| `status` and `session` | `created` has no session. `starting` records the VM start time. `running` requires `session.guest` with the observed architecture, version and readiness time. Teardown can retain those observations for the report. Only `deleted` with verified absence and a released reservation permits a pass. |
| `application.installation` | The artifact, checksum, any required transfer digest, architecture and installer token belong to the same completed installation. |
| `application.launch` | A completed launch records the application and token. A combined `start` also needs `application.setup.status` equal to `confirmed`. |
| `credentials.status` | `unused` permits ordinary capture. `omitted` marks recording discarded before lookup. `pending` records delivered fields and `cleared` confirms all were cleared. `entering`, `clearing` or `unsafe` require cleanup and block a pass. |

## Guest video

The `--record-video` option samples the whole local guest desktop, including dialogs and notifications outside the tested window. It opens no host folder share and captures neither the Mac desktop nor audio. The host encodes the sampled frames as H.264 in an MP4 file. Capture and encoding add work and the sampling rate can vary.

| Guest | Capture source | Target rate |
| --- | --- | --- |
| macOS | Guest Peekaboo Bridge | 3 fps |
| Linux, either mode | Guest X11 root window | 8 fps |
| Windows | InteractiveToken console through the run's verified bridge client | 8 fps |

Frames travel over one key-only SSH connection. On macOS and Linux the host requests one frame at a time. On Windows the bridge controls the frame rate and uses a separate interactive capture process so the task remains available for UI actions. It checks the active console on every frame. A second key-only SSH command signals a per-recording Windows event to stop capture. The original connection must still return an acknowledgement from the capture process.

On a recorded Windows clone the interactive capture process starts a fresh, console-free copy of the verified UI runner for each launch, observation, WinApp action or health check. This keeps PowerShell windows from covering the app. A local pipe accepts only a fixed start signal. The client verifies the process IDs for both pipes and the active desktop session. Credential operations always use the original one-shot task. The registered task and the application's launch settings stay unchanged.

No frame files are written in the guest. The encoder holds the previous frame when capture falls behind. Reaching two hours or 2 GiB blocks the recording. Before credential access, the harness requires a positive stop acknowledgement, clean transport exit and removal of the video.

Inspect `video.status` in the output of `bin/exuvia status --run-id <id>`.

| Status | Meaning |
| --- | --- |
| `requested` | Recording was selected at run creation. |
| `recording` | Capture started after guest readiness. |
| `saved` | `video.path` is `evidence/recording.mp4`. The report and launcher verify the file size and SHA-256 against `video.bytes` and `video.sha256`. |
| `failed` | The run cannot pass. Confirm the guest was deleted. If the worker could report the failure, `.video/failure.json` contains a reason code and whether it got the first frame. |
| `omitted` | Credential entry stopped capture and removed all recording data before the credential was retrieved. Recording cannot resume. |

## Linux architecture checks

Select `--platform linux --linux-x64` at run creation for an amd64 DEB or x86_64 AppImage. The separate Tart template provides Rosetta and x64 libraries. The Ubuntu kernel and desktop remain ARM64. The default template accepts arm64 or `all` DEBs and AArch64 AppImages.

Use `bin/exuvia doctor --linux-x64` to check the dedicated template. For an x64 smoke test, verify `linux_x64` is true in `state.json`. After boot, `linux-x64-ready.txt` should contain `exuvia-rosetta-x86_64`. Inspect `linux-x64.stderr.log` if translation fails. After installation, check that `session.guest.architecture` is `aarch64`, `application.installation.architecture` matches the package or executable and `application.installation.x64_emulated` is true. An architecture mismatch is `BLOCKED`. See [Linux acceptance](acceptance.md#ubuntu-arm64) for the two protocols.

## Linux DEB installation

The guest checks dependencies against its installed packages first. If they suffice, `dpkg` installs the uploaded file directly. If dependencies are missing, APT can download them from the configured Ubuntu repositories. A repository package with the same version and a different SHA-256 blocks that path. The installer checks the installed package version, architecture and desktop entry. The [Linux x64 fixture](../tests/exuvia/linux-x64.md) has all its dependencies in the template.

## Windows installation and diagnostics

The verified Windows installer checks the uploaded file against the host SHA-256 before inspecting or installing it. A successful installation must return exactly one matching digest. The controller records the guest path and digest in `install/transfer-proof.json`. This applies to Fusion and KVM.

Helper setup reserves an empty staging directory for `start`. Later `install` calls create separate directories so a delayed upload cannot replace the next attempt’s file. Existing staging slots and directory junctions block the transfer.

The collector keeps PowerShell progress and errors in adjacent `*.stderr.log` files so JSON output can be parsed directly. Process, application event and Windows Error Reporting inventories are arrays, including `[]` for an empty inventory. Credential entry also removes and suppresses the event and error-reporting stderr logs.

- The fixed command is `msiexec /i <artifact> /qn /norestart /l*v <run-owned log path>`. The logging flag captures skipped components even if the installer exits successfully. The guest log at `C:\ProgramData\exuvia\runs\<run-id>\install\msiexec.log` is retained as `install/msiexec.log` unless credential entry makes collection unsafe.
- The guest helper waits for `msiexec` to exit before it resolves the installed executable, and takes the status from that process. `msiexec.exe` is GUI-subsystem, so PowerShell's call operator does not block on it: without an explicit wait the resolver probes a machine whose install is still in flight, and a payload large enough to lose that race is reported as a package that installed nothing. Every fact in the resolution diagnostics below therefore describes a settled machine, which is what makes "not registered at all" mean what it says.
- Windows MSI installation reads ProductCode, ProductName, and executable filenames from the package, then consults Windows Installer and uninstall-registry `InstallLocation` values before falling back to Program Files. Portable PE still requires `--app-name` and installs to `C:\ProgramData\exuvia\runs\<run-id>\apps\<app-name>.exe`.
- `--app-name` stays optional for MSI, but when supplied it names the exact executable to resolve and is tried on its own before the full declared set. A package that declares several executables cannot be resolved from the package alone — every declared name matches, so a completely correct install still yields more than one candidate. Supply `--app-name` for any multi-executable MSI. It selects among executables the package already declares; it never invents one.
- When MSI resolution finds no executable, the `BLOCKED` message additionally reports the registration Windows Installer actually holds for the product code — per-machine or per-user assignment, `DisplayVersion`, `InstallLocation`, `InstallSource`, and the matching uninstall entry in `HKLM`, `HKLM\WOW6432Node`, or `HKCU`, each value distinguished as a real value, `<empty>`, or `<unset>`. It then reports one time-bounded search of the system volume outside the roots already scanned, stating either where the declared executables were found or how many directories were walked before the search completed or hit its bound. Read `install/msiexec.log` alongside that message: an install location that is absent, a product that is not registered at all, and a component that Windows Installer skipped are three different failures with three different next steps.

The installed token is a macOS application path, `desktop:<desktop-file-id>` for a Linux `.deb`, `exec:/opt/exuvia/apps/<name>.AppImage` for an AppImage, or the absolute Windows executable path emitted by the Windows installer. Linux validates each artifact against the mode selected at run creation. Windows validates the MSI or portable PE machine type and uses Windows on ARM emulation for x64 applications.

The Windows interactive runner launches only the exact installed executable beneath Program Files or a harness-owned application path. It rejects arbitrary executable paths and never resolves a command through `PATH`. Its Program Files allowlist is the same set the installer resolves from — the environment's own roots plus `ProgramW6432` and the literal native, x86, and ARM roots — so a path the installer accepted can never be rejected at launch on an ARM64 guest.

## Windows ARM expectations

For `inspect` and `see`, `data.windows` preserves the full WinApp window tree with its original child lists. The flat `data.ui_elements` index includes each control’s own driver fields in `raw`. Read descendants from `data.windows` so nested panels need only one copy of each subtree in the evidence.

Before app installation, one interactive request launches the fixed Notepad fixture, waits for its window, enters a run-specific marker with real input, reads it back and captures the window. It closes the exact process it started, including on failure. The host checks the process ID, window handle, text, dimensions and nonblank pixels. Typing can add an asterisk to the Notepad title. The fixture identity stays in the readiness evidence. It never becomes the default target for later UI input.

For the usual 60-second app launch, one new console task starts the installed executable once and queries its window by process ID. Only a read-only query can repeat. The bridge caps each request at 60 seconds, so longer explicit launch budgets use separate window queries after a single launch. Ambiguous results block selection.

The scheduled task detaches from its own PowerShell console before accepting work so the console cannot obscure the app. A `see` request selects, inspects and captures the app window in one task. The title and handle must agree throughout. For a non-secret checkpoint, the same task also captures the full interactive desktop. It leaves other windows in place.

If SSH succeeds but the interactive task fails, read `windows-bridge.log` and `windows-console.json`. The latter records task status, Explorer sessions, script parser failures and the test account's expiry state. An expired test account, LogonUI and no Explorer session indicate a blocked desktop. Replace an affected image through [template setup](template-setup.md). A manifest refresh cannot alter the guest account. A pre-install console image may also be available in `evidence/windows-console.png`.

The local Windows target is an unencrypted Windows 11 ARM golden VM in VMware Fusion, using the `admin` autologon console account and a fixed `1440x900` display. It requires a named clean snapshot, VMware Tools, key-only OpenSSH, the `\Exuvia\Interactive` InteractiveToken task and `exuvia-interactive-v1` local pipe, and checksum-pinned native ARM64 WinApp CLI v0.5.0 at `C:\ProgramData\exuvia\winapp.exe`. The verified manifest pins the clean snapshot's unique UID as well as its name. Both `doctor` and `up` reject a stale or missing template manifest. On the fresh clone, `up` must prove an active, unlocked local console through foreground input, exact marker readback, WinApp inspection and a nonblank screenshot before the application runs.

The image supplies only the substrate that cannot be replaced over SSH. Immediately after key-only OpenSSH answers and before the first bridge call, `up` ships the current run-time helpers and reads each file's SHA-256 back from the guest. `install-artifact.ps1` and `bridge-client.ps1` go to `C:\ProgramData\exuvia\runs\<run-id>\helpers\`; the host chooses where it invokes those from, and a directory the SSH session creates is one the session owns. It cannot write the top level of `C:\ProgramData\exuvia`, whose files the elevated provisioner wrote. `interactive-runner.ps1` is the exception — the registered scheduled task names its exact path — so `up` compares the image's copy against the working tree and uploads only if they differ.

Evidence is `windows-helpers-ready.json` in the result directory and `windows_runtime_helpers` in run state. A helper that cannot be uploaded, cannot be fingerprinted, or whose guest hash differs from its working-tree source is `BLOCKED` and tears the clone down: continuing would report a verdict produced by stale helper code. Helpers the image carries were copied from the tools ISO and arrive read-only, so `up` clears that attribute before writing over one; the directory itself was always writable. Helpers ship once per `up`, so an edit made after `up` reaches the guest on the next `up`, not the next `install`.

The golden VM has no vTPM and no Fusion encryption. Windows 11 enforces TPM only during setup, and the answer file's LabConfig bypass clears that check, so the image needs neither. Fusion mandates encryption for a virtual TPM, and that single requirement was the only reason a Keychain password ever existed in the Windows path; without the vTPM there is no password to store, stream, or protect. The harness creates a **full clone**, not a linked clone, from the exact recorded clean snapshot UID. Never pass `vmrun -vp`; `vmrun` is allowed only for running-VM inventory liveness proof. Guest commands and transfers remain on the dedicated key-only OpenSSH/SCP path, never `vmrun -gu/-gp`.

Windows ARM is not a native x64 release gate. Windows can emulate x64 user-mode applications, but it does not emulate x64 kernel drivers. Drivers, kernel integrations, shell extensions, architecture-specific native libraries, GPU behavior, and performance require native target coverage. Every Windows report must state the artifact machine type and, for x64, that the result is emulated smoke coverage.

The image is built from Microsoft's evaluation media by an unattended install, and no product key is invented. A freshly built template measures `LicenseStatus=1` (Licensed) with roughly 90 days of evaluation grace recorded in `guest.license.graceMinutesRemaining`; as that grace runs out the same image moves to `LicenseStatus=5` (Notification). Both are accepted deliberately — template verification rejects only `LicenseStatus=0` — so the manifest's recorded status tells you where in that window an image sits, and a template old enough to read `5` is not thereby broken.

Windows evaluation images can show a license watermark in the bottom-right corner of the guest desktop. Check the full desktop at each checkpoint. If the watermark appears in a screenshot or recording, identify it in the report as a property of the guest image.

Windows run-time guest helpers—`install-artifact.ps1`, `interactive-runner.ps1`, and `bridge-client.ps1`—take effect on the next `up`, because `up` uploads them to their fixed guest paths and proves each by hash readback. Every other change under `libexec/guest/**`, and any change to the Windows substrate under `libexec/template/windows/`, remains inert until its golden image is re-provisioned. Use the recoverable `template prepare --platform <platform> --replace` and `template verify --platform <platform> --replace` workflow in `docs/template-setup.md`; never rename a Tart VM or move a manifest aside manually.
