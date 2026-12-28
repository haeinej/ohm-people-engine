# Security and privacy

Use disposable workspaces and synthetic messages for evaluation. This developer preview has not had an independent security audit.

- Keep tokens, cookies, recovery keys, databases, provider exports, photos and signing material outside the repository. Never use an existing app data directory as the engine workspace. The iMessage pane is an explicit, optional read-only connection to the Mac Messages database. Giving it permission can expose personal history. Use a separate test Mac account. The demos generate a fresh key on each run. Abrupt termination may leave temporary files behind.
- SQLite stores encrypted payloads using CryptoKit AES-GCM. File sizes, schema, row counts, opaque identifiers and access patterns can still reveal information. Encryption does not protect data in a running host or prevent rollback of an entire workspace.
- The host supplies a 32-byte workspace key over a pipe. Only run a trusted companion executable. The owner client can access the entire workspace. Keep it inside the host. Issue a scoped reader only after explicit consent, limit the routes and time range, and revoke it when done. A Swift type alone cannot sandbox untrusted code.
- Credentials for a provider belong in your adapter's secure storage. Avoid putting them in events, arguments, logs or diagnostics. Fixtures with service names use synthetic data only.
- Run `python3 scripts/audit.py` after staging changes. It checks tracked paths and staged blobs for common mistakes. Review the diff manually as well.

## Account panes

The example starts on Local demo. Choosing a provider, approving access and signing in can link a real device. A new pairing may end a session elsewhere. The app does not import sessions from your browser. Web sign-in uses a private WebKit store. Choosing Connect passes only selected session fields from that window to the local worker. Use only trusted builds and review the checkout and provider dependencies first.

Review send displays the target and text before requesting an external action. A timeout is not proof of failure. Never automatically repeat an uncertain send. Disconnect closes the local worker. Revoke linked devices and tokens with the provider separately. Messages may be cached until disconnect or application exit. Quitting unexpectedly can leave encrypted temporary files.

## Reporting

Do not post private data, credentials or exploit details in an issue. Use GitHub's private vulnerability reporting option if available. Otherwise open a minimal issue asking the maintainer for a private contact channel. Include only the affected component and revision.
