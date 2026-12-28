# Privacy Policy

Last updated: 28 December 2026

Scripta is a local-first note-taking app. This policy describes what data the
app handles and where it goes. The short version: **your notes stay on your
device unless you explicitly configure synchronization with a server of your
own choice.**

## Data stored on your device

Notes, folders, attachments, settings and the local search index are stored
only on your device (local SQLite database and app storage). The developer
does not operate a hosted service for Scripta and receives none of this data.

## No tracking

Scripta contains no advertising, no analytics, no telemetry and no
third-party trackers, and it does not use Google Play Services. Remote images
referenced inside notes are not loaded over the network. External links are
opened only when you tap them, in your browser or the app you choose.

## Optional self-hosted synchronization

Synchronization is optional and off until you configure it. If you connect
Scripta to a sync server, the app sends your notes, attachments, settings and
authentication data **only to the server address you entered**, which you or
someone you trust operates. The developer does not receive, store or process
that data and is not the operator of your server. The privacy practices of
that server are the responsibility of whoever operates it; if you self-host,
that is you.

Authentication tokens are kept in the platform's secure storage where
available.

## Backups and exports

ZIP backups and Markdown exports are created only when you request them and
are written where you choose. Anyone with access to an exported file can read
its contents, so store exports accordingly.

## Permissions

On Android, Scripta requests only the `INTERNET` permission, used for the
optional synchronization described above. File and folder import uses the
system file picker / Storage Access Framework, so the app can access only
what you select.

## Deleting your data

You can delete notes and attachments inside the app at any time, export
everything before doing so, and remove all local data by uninstalling the
app. Data synchronized to a server must be deleted on that server, by its
operator.

## Children

Scripta is a general-purpose note-taking tool and is not directed at
children. It collects no personal data from anyone, including children.

## Changes to this policy

Changes are published in this file in the project repository, with the date
above updated. The version that applies to a release is the one included in
that release.

## Contact

For privacy questions, security reports or anything else about Scripta, write
to **info@poppi.cc** or open an issue at
<https://github.com/rizzonicola/Scripta/issues>.
