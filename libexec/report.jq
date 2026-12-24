# Render the same evidence for individual report and finish commands.
def field($name; $value): "- \($name): `\($value)`";
def optional($name; $value):
  if $value == null or $value == "" then empty else field($name; $value) end;
def fallback($value; $default):
  if $value == null or $value == "" then $default else $value end;
def seconds: try fromdateiso8601 catch 0;
def timing($name; $at; $suffix):
  if ($at // "") == "" then empty
  else "- \($name): \($at) (\(($at | seconds) - (.started_at | seconds))s\($suffix))" end;

(.platform // "macos") as $platform |
(.hypervisor // (if $platform == "windows" then "fusion" else "tart" end)) as $backend |
if (["macos", "linux", "windows"] | index($platform)) == null then error("invalid report platform") else . end |
"# Exuvia report: \($outcome)", "", $summary, "", "## Run", "",
field("Run ID"; $id),
field("Platform"; $platform),
field("Hypervisor"; $backend),
field("Execution host"; .execution_host // "local"),
field("Template"; .template_name // "unknown"),
field("Template manifest"; .template_manifest // "not recorded"),
optional("Template VMX"; .template_vmx),
field("VM"; .vm_name // "not recorded"),
field("SSH user"; .ssh_user // $user),
field("SSH authentication"; .ssh_authentication // "public-key-only"),
field("Remote shell"; .remote_shell // (if $platform == "windows" then "powershell.exe" else "posix" end)),
field("UI driver"; .ui_driver // "not recorded"),
field("Guest version"; .guest_version // "not recorded"),
field("Architecture"; .architecture // "not recorded"),
optional("Guest build"; .guest_build),
optional("Guest update level"; .guest_update_level),
optional("Guest tools"; .guest_tools_version),
optional("UI driver version"; .ui_driver_version),
optional("Fusion VMX"; .vmx_path),
optional("Fusion snapshot"; .fusion_snapshot),
(if $backend == "kvm" then
  "- Fidelity: native x64 CPU/OS in a disposable KVM guest; graphics and hardware behavior remain VM-specific",
  (if $platform == "linux" then "- Display protocol: X11; Wayland is not covered" else empty end)
elif $platform == "linux" and .linux_x64 == true then
  "- Fidelity: x64 application smoke check using Rosetta on Ubuntu ARM64",
  "- Coverage excludes native x64 kernel, driver and performance behavior.",
  "- Display protocol: forced X11; Ubuntu's default Wayland path is not covered"
elif $platform == "linux" then
  "- Fidelity: arm64 smoke gate only; this is not native x64 release coverage",
  "- Display protocol: forced X11; Ubuntu's default Wayland path is not covered"
elif $platform == "windows" then
  "- Fidelity: Windows 11 ARM smoke gate only",
  "- x64 emulation limitations: does not cover native x64 drivers, shell extensions, native libraries, GPU behavior, or performance"
else empty end),
field("Repository"; .repo),
field("Origin"; fallback(.origin; "none")),
(field("Revision"; .revision) + " (dirty: \(.dirty))"),
field("Artifact"; fallback(.artifact; "not installed")),
optional("Artifact architecture"; .artifact_architecture),
optional("x64-emulated smoke"; .x64_emulated_smoke),
field("Cleanup"; .status),
field("Secret-bearing"; .secret_bearing // false),
(if .secret_bearing then
  (field("Keychain aliases"; fallback([.secret_uses[]?.alias] | unique | join(", "); "none")) + " (values omitted)"),
  (if $platform == "linux" then
    "- Sensitive evidence: application journals, coredumps, session errors, and application unit logs omitted"
  elif $platform == "windows" then
    "- Sensitive evidence: Windows Event Logs, Windows Error Reporting (WER), PowerShell logs, and application logs omitted"
  else
    "- Sensitive evidence: application unified logs and diagnostic-report archives omitted"
  end)
else empty end),
optional("Artifact checksum"; $checksum),
"", "## Timings", "",
"- Artifact-ready/run-created: \(.started_at)",
timing("VM ready"; .ready_at; ""),
timing("Artifact installed"; .installed_at; " cumulative"),
timing("App launched"; .app_launched_at; " cumulative"),
timing("Evidence collected"; .collected_at; " cumulative"),
timing("Cleanup finished"; .finished_at; " total"),
(if (.finished_at // "") == "" then empty
 elif (.finished_at | seconds) - (.started_at | seconds) > 720 then
  "- Timing: exceeded the 12-minute functional baseline"
 else "- Harness acceptance: within 12-minute functional baseline" end),
(if $details_file != "" then "", "## Test details", "", $details else "" end),
"## Evidence", "",
"- [Action timeline](timeline.md)",
(if $video_valid and .video.status == "saved" and .secret_bearing == false then
  "- [Guest recording](evidence/recording.mp4) (silent H.264, \(.video.duration_seconds)s, \(.video.bytes) bytes)"
elif $video_valid and .video.status == "omitted" and .secret_bearing then
  "- Guest recording discarded before credential entry."
elif has("video") then
  "- Guest recording unavailable or unverified."
else empty end),
(if $have_request then "- [Executed request](executed-request.md)" else empty end),
"", "See `evidence/`, `install/`, `logs/`, and the platform readiness JSON files beside this report."
