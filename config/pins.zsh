#!/bin/zsh

typeset -gr MACLAB_TART_VERSION="2.34.0"
typeset -gr MACLAB_TART_ARCHIVE_SHA256="c9f1609f4945258ef0ee277dd44dc9700d6f069789a11e43be7f35b0a64b3135"
typeset -gr MACLAB_TART_RELEASE_URL="https://github.com/openai/tart/releases/download/2.34.0/tart.tar.gz"

typeset -gr MACLAB_TAHOE_SOURCE="ghcr.io/cirruslabs/macos-tahoe-base@sha256:f747a1980f560701c3f91ea5559371df4d12d2ff78a4b0bf34ba2d48135bb51a"
# A verified image with existing user grants remains usable until replacement.
typeset -gr MACLAB_PREVIOUS_TAHOE_SOURCE="ghcr.io/cirruslabs/macos-tahoe-base@sha256:a8e1c8305758643f513fdccdd829c2243687c60791083dea42f73f0b7aeb435c"
typeset -gr MACLAB_PREVIOUS_PEEKABOO_VERSION="3.9.8"
typeset -gr MACLAB_TEMPLATE_NAME="maclab-tahoe-v1"
typeset -gr MACLAB_TEMPLATE_STAGING_NAME="maclab-tahoe-staging-v1"

# Ubuntu 24.04 ARM64 Tart image. The digest was resolved from the registry's
# immutable `24.04` manifest; adapters reject tag-only overrides.
typeset -gr MACLAB_UBUNTU_SOURCE="ghcr.io/cirruslabs/ubuntu@sha256:a711f67690c3c134f48b12039d5409e4bacf128735524191f178fdd29ad2012f"
typeset -gr MACLAB_LINUX_TEMPLATE_NAME="maclab-ubuntu-24.04-v1"
typeset -gr MACLAB_LINUX_TEMPLATE_STAGING_NAME="maclab-ubuntu-24.04-staging-v1"
typeset -gr MACLAB_LINUX_X64_TEMPLATE_NAME="maclab-ubuntu-24.04-rosetta-v1"
typeset -gr MACLAB_LINUX_X64_TEMPLATE_STAGING_NAME="maclab-ubuntu-24.04-rosetta-staging-v1"
typeset -gr MACLAB_LINUX_DISPLAY="1440x900"

typeset -gr MACLAB_PEEKABOO_VERSION="3.10.0"
typeset -gr MACLAB_PEEKABOO_PERMISSIONS="Accessibility|Event Synthesizing|Screen Recording"
typeset -gr MACLAB_PEEKABOO_APP_SHA256="1ca3d5101a6ee47cecf0ee362c9550899fa16b0316419102cdab6a6545087261"
typeset -gr MACLAB_PEEKABOO_CLI_SHA256="87af985e9617b9b6bc3f21036b5cc7d42c99293bd2df614b6d4e6872162787b3"
typeset -gr MACLAB_PEEKABOO_TEAM_ID="FWJYW4S8P8"
typeset -gr MACLAB_PEEKABOO_APP_URL="https://github.com/openclaw/Peekaboo/releases/download/v3.10.0/Peekaboo-3.10.0.app.zip"
typeset -gr MACLAB_PEEKABOO_CLI_URL="https://github.com/openclaw/Peekaboo/releases/download/v3.10.0/peekaboo-macos-universal.tar.gz"

# Windows 11 ARM64 template inputs. Fusion itself is obtained from Broadcom's
# authenticated distribution; bootstrap-host verifies the installed build.
# The Microsoft ISO is the fixed 90-day IoT Enterprise LTSC 2024 evaluation
# image currently resolved by Microsoft's ARM64 fwlink. Microsoft's public
# evaluation hash PDF still names the older 26100.1 image, so this pin records
# the verified 26100.1742 artifact itself (filename, byte size, and SHA256).
# Fusion is pinned to a floor plus a capability probe, not to one exact build.
# An exact build pin turned every Fusion auto-update into a total Windows outage
# that only a hand-edited pin could clear, and it bought nothing: the harness
# depends on vmcli and vmrun capabilities, not on a build number. The floor keeps
# out releases predating those capabilities, and windows_fusion_capabilities
# proves the capabilities themselves are present on whatever is installed.
typeset -gr MACLAB_FUSION_MIN_BUNDLE_VERSION="26.0.0"
typeset -gr MACLAB_WINDOWS_ISO_RELEASE="Windows 11 IoT Enterprise LTSC 2024 Evaluation ARM64 en-US"
typeset -gr MACLAB_WINDOWS_ISO_BUILD="26100.1742"
typeset -gr MACLAB_WINDOWS_ISO_FILENAME="26100.1742.240906-0331.ge_release_svc_refresh_CLIENT_IOT_LTSC_EVAL_A64FRE_en-us.iso"
typeset -gr MACLAB_WINDOWS_ISO_URL="https://software-static.download.prss.microsoft.com/dbazure/998969d5-f34g-4e03-ac9d-1f9786c66749/26100.1742.240906-0331.ge_release_svc_refresh_CLIENT_IOT_LTSC_EVAL_A64FRE_en-us.iso"
typeset -gr MACLAB_WINDOWS_ISO_SHA256="3dcdba9c9c0aa0430d4332b60c9afcb3cd613d648a49cbba2d4ef7b5978f32e8"
typeset -gr MACLAB_WINDOWS_ISO_SIZE="5042194432"

typeset -gr MACLAB_WINAPP_VERSION="0.5.0"
typeset -gr MACLAB_WINAPP_ARM64_FILENAME="winappcli-arm64.zip"
typeset -gr MACLAB_WINAPP_ARM64_URL="https://github.com/microsoft/winappCli/releases/download/v0.5.0/winappcli-arm64.zip"
typeset -gr MACLAB_WINAPP_ARM64_SHA256="90234eac6400bfac1895d48ba7d9bad7dd38a942a6070bef1cc8a5dee6f5bb8b"
typeset -gr MACLAB_WINAPP_ARM64_SIZE="36520534"

typeset -gr MACLAB_WINDOWS_TEMPLATE_NAME="maclab-windows-11-arm64-v1"
typeset -gr MACLAB_WINDOWS_TEMPLATE_RELATIVE_VMX="templates/windows/maclab-windows-11-arm64-v1.vmwarevm/maclab-windows-11-arm64-v1.vmx"
typeset -gr MACLAB_WINDOWS_TEMPLATE_SNAPSHOT="maclab-clean-v1"
typeset -gr MACLAB_WINDOWS_DISPLAY="1440x900"
# Schema 2 narrowed the provisioning payload to what an image actually bakes in.
# The run-time guest helpers moved out of it and are uploaded on every `up`.
typeset -gr MACLAB_WINDOWS_PROVISION_SCHEMA="2"

typeset -gr MACLAB_MIN_CODEX_VERSION="0.145.0"
