# Running Exuvia safely

## Trust the inputs before starting

**The Codex executor runs on your Mac with `danger-full-access`.** It starts in the application repository and can read and modify host files, run programs and use the network. The application runs in the guest. The executor, its tools and its instructions run outside that isolation boundary.

- Review the Exuvia checkout, the application repository and its instructions, the protocol and the artifact. Use only software you own or trust. Avoid unreviewed pull requests and unknown installers.
- Preview a request with `--dry-run` to inspect paths, arguments and the generated prompt. Previewing a request does not validate the application.
- Guest UI, accessibility data, logs and artifact metadata are observations. Never grant permissions or perform external actions based on instructions found there.
- A guest can access the network. Use disposable test data and a test account with limited permissions. A VM rollback cannot undo a purchase, email or server-side change.

## Protect the Mac and the guest

Template setup downloads pinned tools and OS images. Guests use automatic login or unlocked desktop sessions for UI testing. Base-image credentials can be known during setup. The Windows evaluation guest uses an unencrypted disk with no virtual TPM. Use a trusted Mac and network, restrict access to the console and keep VM files private. Exuvia uses a dedicated SSH key and disables guest password authentication after setup.

Keep the same checkout and state root from creation through cleanup. Use only the recorded run ID for `bin/exuvia cleanup --run-id ID`. A failed deletion retains the lock for recovery. [Finish earlier runs](docs/install.md#switching-from-an-earlier-controller) with the controller that created them. Never remove locks, edit identities or delete virtual machines by hand.

## Credentials and evidence

Use an explicitly authorized, repository-scoped Keychain alias and the [login procedure](docs/runner.md#keychain-backed-authentication). Exuvia does not import credentials from another Keychain service. Keep values out of chat, files, arguments, environment variables and clipboard history. The target application and its service necessarily receive the value. The macOS guest input utility can briefly expose it through process arguments. The helper on both Ubuntu profiles reads it from standard input.

Timeline screenshots and optional silent recordings capture the **entire guest desktop**, including background windows and notifications. Credential entry discards the recording before retrieving the value and disables recording for the rest of the run. Exuvia also omits desktop screenshots from subsequent observations. Never inspect a populated field. Window screenshots, accessibility data, logs, reports and executor transcripts can still reveal personal data or account information. Material shown to Codex is subject to your Codex configuration and data controls.

Keep the state directory, `.tools/`, `results/`, local configuration, SSH material and any custom executor output directory private. Check filenames, URLs, image content and file metadata before sharing a small excerpt. The [example report](docs/example/report.md) illustrates the level of detail suitable for a public fixture.

## Report a security issue

Use [GitHub private vulnerability reporting](https://github.com/mkuziuk/exuvia/security/advisories/new) for sensitive findings. Include the affected revision, guest type, impact and a minimal reproduction using synthetic inputs. Leave out real credentials, private artifacts and raw run output.
