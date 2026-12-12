# Windows text-only backups

A small PowerShell command-line add-on around SlackDump. The caller supplies
the workspace and selection on every invocation. The code contains no user,
organization, workspace, scheduling service, or AI-agent configuration.

## Requirements

- Windows 10/11 with Windows PowerShell 5.1 or PowerShell 7.
- Installed Google Chrome or Microsoft Edge, permitted by your organization.
- Slack access and normal SSO/MFA for the account being backed up.
- SlackDump built with the `-canvases` option included in this branch.

No Python, Node, SQLite download, PowerShell package, Slack app registration,
AI service, or MCP server is required. SQLite inspection uses Windows'
`winsqlite3.dll` in read-only mode. Capture and dedupe are performed by SlackDump.

### Build SlackDump

Successful **Windows backup add-on** workflow runs attach a
`slackdump-windows-backup` artifact containing the tested Windows executable,
license, and `checksums.txt`. You can download it from this repository's Actions
tab, verify its SHA-256 checksum, and extract it outside the checkout. End users
using that artifact do not need Go installed.

Alternatively, build from source:

From the repository root, using the normal Go version required by `go.mod`:

```powershell
go build -o ..\slackdump-runtime\slackdump.exe .\cmd\slackdump
```

Keep the runtime executable and private output outside the source checkout.
The add-on refuses incompatible executables instead of silently dropping its
Canvas exclusion. Stock v4.6.0's `-files=false` alone does not disable separate,
potentially unbounded Canvas-discussion discovery. The new flag defaults to
enabled for ordinary SlackDump users, preserving existing behavior.

## One command, explicit scope

Run directly from PowerShell. These are placeholders, not real workspaces:

```powershell
# Specific conversations, including their threads.
.\contrib\windows-backup\Backup-Slack.ps1 `
  -WorkspaceUrl 'https://example.slack.com' `
  -OutputDirectory '..\private-slack-backup' `
  -SlackDumpPath '..\slackdump-runtime\slackdump.exe' `
  -Channels C0123456789,C0987654321 `
  -Days 90

# All of this account's DMs/group DMs, plus its Starred conversations.
.\contrib\windows-backup\Backup-Slack.ps1 `
  -WorkspaceUrl 'https://example.enterprise.slack.com' `
  -TeamId E0123456789 `
  -OutputDirectory '..\private-slack-backup' `
  -SlackDumpPath '..\slackdump-runtime\slackdump.exe' `
  -AllDms -AllGroupDms -Starred -Days 90
```

Selections are combined and deduplicated. `-Channels` accepts conversation IDs
or normal Slack conversation/message URLs; a message URL selects its conversation.
Comma-separated IDs work with `powershell.exe -File` as well as direct invocation.
No selector means an error, never the whole organization. Channel names are not
resolved through a potentially enormous company-wide directory search.

`-PlanOnly` validates arguments and prints the intended window/selection without
authenticating, contacting Slack, or creating output files. It does not resolve
dynamic DM/Starred selectors until a real run.

### Useful optional arguments

- `-Days 1..90`: hard maximum request window; defaults to 90.
- `-OverlapHours 0..2160`: bounded reread for edits/late replies; defaults to 24.
  A larger overlap costs more API time but does not create daily archive copies.
- `-BatchSize 1..1000`: conversations per native session; defaults to 50.
  Normal browser authentication is refreshed between batches, without releasing
  the run's exclusive lock or creating another archive.
- `-BrowserPath`: approved Chromium-family executable if automatic discovery
  is not appropriate.
- `-ProfileDirectory`: dedicated profile outside the checkout. Defaults below
  the output directory, never to your ordinary browser profile.
- `-TeamId`: explicit credential workspace/org ID when the supplied URL is
  ambiguous or opens an Enterprise workspace directory. It selects the client
  without guessing a workspace card. Use the organization context for an
  organization-wide selection. This remains caller configuration, not source.
- `-SsoButtonText`: exact login-button text if automatic single-provider
  selection is ambiguous. Actual organization details belong only in the caller.
- `-LoginTimeoutSeconds`: time to finish normal SSO/MFA, default 120.
- `-CaptureTimeoutSeconds`: deadline per native invocation, default six hours.
- `-NoJsonExport`: retain only the native SQLite archive and run metadata.

## Authentication

The first run opens the dedicated browser when needed. Complete normal SSO/MFA.
Later runs reuse/refresh that profile, but must stop clearly when human
authentication is required. They do not defeat organization restrictions,
disable browser security, install extensions, or register a Slack application.

Each run and subsequent batch revisits the supplied workspace front door before
importing its session. A valid in-browser Slack token alone does not prove that short-lived
SSO/proxy cookies are still fresh. Enterprise workspace directories may require
the caller's explicit `-TeamId` to return to the intended client.

A native authentication failure, HTTP 403, or recognized temporary HTTP/TCP/DNS
transport failure permits one fresh authentication and retry of that
batch. A second failure stops the run. Retrying never extends cookie validity,
changes security permissions, or marks a failed native session complete.
Ordinary bad-argument and permission errors stop visibly. Batching reduces snapshot-expiry exposure but cannot
guarantee that one exceptionally long conversation finishes before expiry.

Only credential and conversation-catalog metadata are read through the browser.
Actual history is captured by SlackDump. DM/group-DM enumeration follows every
returned cursor; the partial initial-client/counts lists are not used as full
coverage. Starred selection comes from the client's stored section metadata,
not the subset currently rendered in the sidebar.

The full relevant Slack cookie set is passed locally into SlackDump's native
encrypted cache. No token/cookie is placed in process arguments or normal logs.
Its brief cookie-file input is replaced with Windows DPAPI ciphertext after
import. The compatibility adapter preserves session-cookie lifetime semantics;
it does not extend server-side expiry. Real profiles, credentials, and outputs
must remain outside the source checkout and outside public repositories.

## What each run does

1. Validates explicit arguments and acquires an exclusive output-directory lock.
2. Refreshes authentication and resolves only the requested selectors.
3. Fixes one UTC end time and a lower bound no more than 90 days earlier.
4. Generates explicit bounded channel/known-thread ranges. Successful per-entity
   checkpoints also cover empty conversations, preventing repeated initial scans.
5. Captures bounded batches into one native SQLite archive with files, avatars,
   and Canvases off. Every batch uses the same fixed UTC request window.
6. Verifies each new finished native session, final selected-channel pages, date
   bounds, disabled binary/Canvas acquisition, and absence of unselected channels.
7. Runs native exact dedupe and advances only the verified batch's checkpoints,
   preserving distinct edited observations and old history.
8. Reports whole-run completion and refreshes the single JSONL export only after
   every selected conversation has completed. Batch counts and native session IDs
   are included in the structured result.

There is no daily full-snapshot copying, automatic pruning, or file deletion.
Exact dedupe removes repeated identical observations; distinct edits remain in
the native archive. The JSONL view selects one latest meaningful observation per
message key. Older local history remains even when it has expired from Slack.

## Output

```text
private-slack-backup/
  archive/slackdump.sqlite    Native, unencrypted cumulative archive
  messages.jsonl             One readable current message per key
  latest-result.json         Current/final status for a monitoring caller
  runs/<run-id>/             Plan, scope, logs, result, and private scratch
  .state/                   Lock, checkpoints, and dedicated browser profile
```

Slack attachments, images, avatars, and Canvas contents are not acquired. File
names, links, and other metadata embedded in ordinary message JSON can remain.
Software/browser assets needed for normal authentication are not message-file
backups.

Use the normal local viewer:

```powershell
..\slackdump-runtime\slackdump.exe view -listen 127.0.0.1:8080 ..\private-slack-backup\archive
```

Plaintext tools can search `messages.jsonl`; SQLite tools can query the archive.
Nothing is uploaded to a hosted viewer. Do not expose the viewer to the network.

## External supervision

The add-on creates no scheduled task. Any external scheduler, including an AI
supervisor, can pass arguments, run this command, wait for termination, and read
its exit status plus `latest-result.json`. That scheduler's prompt/configuration
may contain private workspace and selection information; keep it out of this
repository. The backup makes no AI/MCP calls and does not depend on the scheduler
to choose records or perform acquisition.

Exit codes: `0` completed/plan-only, `10` another run owns the output lock, `1`
failure (including PowerShell parameter-validation failures). The final JSON
contains status, phase, bounded window, counts, output paths, and any error.
Empty conversations are normal, not authentication or capture errors.

## Coverage limits

An old conversation can contain new messages; its creation date is not used as
a cutoff. Request bounds apply to message history/replies, not metadata such as
conversation IDs and profiles. Slack may return an older parent as context for
a recent reply; the result reports these parent-context rows separately.

Deleted/expired messages that were never captured cannot be recovered. Replies
to old parents never present in the local archive may not be discovered through
channel history alone. Edits outside the chosen overlap may require a wider
bounded reread. A native finished session verifies the observed capture, not
mathematical proof of all data Slack could theoretically expose.

Do not delete native SQLite WAL/SHM files while the archive is active. Interrupted
batch attempts do not advance checkpoints. Earlier verified batches remain
checkpointed even if a later batch fails; no cleanup is run automatically.
Catalog/API/schema changes fail visibly rather than expanding
scope or reporting an empty result as complete.

## Testing

Run the small synthetic acceptance script with a compatible local executable.
It creates its fixtures in a caller-supplied directory outside the checkout;
it never connects to a real Slack workspace. Keep real end-to-end credentials,
workspace arguments, message data, and resulting logs local and untracked.

```powershell
.\contrib\windows-backup\Test-Backup.ps1 `
  -SlackDumpPath '..\slackdump-runtime\slackdump.exe' `
  -WorkDirectory '..\synthetic-backup-test'
```

Use a new test directory each time. The script does not delete existing files.
Contributions must keep all real invocation details outside the repository;
use generic placeholders and synthetic fixtures, and review the tracked diff
before publishing. Do not add scheduler-specific defaults or AI/MCP dependencies.
