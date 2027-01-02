# Privacy Policy

Last updated: 2 January 2027

Scripta is a local-first note-taking app. This policy describes what data the
app handles and where it goes. The short version: **your notes stay on your
device unless you explicitly configure synchronization with a server or
WebDAV cloud of your own choice.**

## Data stored on your device

Notes, folders, attachments, settings and the local search index are stored
only on your device (local SQLite database and app storage). The developer
does not operate a hosted service for Scripta and receives none of this data.

## No tracking

Scripta contains no advertising, no analytics, no telemetry and no
third-party trackers, and it does not use Google Play Services. Remote images
referenced inside notes are not loaded over the network. External links are
opened only when you tap them, in your browser or the app you choose.

## Optional synchronization

Synchronization is optional and off until you configure it. You choose one of
two transports, both pointing at infrastructure you control: a self-hosted
Scripta sync server, or your own WebDAV cloud (for example Nextcloud). In
either case the app sends your notes, attachments, settings and
authentication data **only to the address you entered**, which you or
someone you trust operates. With WebDAV, your notes are stored unencrypted in
a folder in your cloud, readable by whoever operates or can access that
cloud. The developer does not receive, store or process that data and is not
the operator of your server or cloud. The privacy practices of that server
or cloud are the responsibility of whoever operates it; if you self-host,
that is you.

Unencrypted `http://` sync to server names and public addresses is
blocked by default for both transports. It becomes possible only if you
explicitly turn off that protection in Settings, after warnings; in that
case credentials, notes and attachments travel in clear text over the
network path to the address you entered and can be read or changed by
anyone on that path. Prefer `https://`.

Authentication tokens are kept in the platform's secure storage where
available. The WebDAV app password is likewise kept in the platform's
secure storage where available and is never written to disk in plain text;
where secure storage is unavailable, it is held only in memory for the
current session or the connection fails.

## Backups and exports

ZIP backups and Markdown exports are created only when you request them and
are written where you choose. Anyone with access to an exported file can read
its contents, so store exports accordingly.

## Permissions

On Android, Scripta requests the `INTERNET` permission, used for the
optional synchronization described above, and the local-network permission
(`ACCESS_LOCAL_NETWORK`), requested only when you connect to a sync server
or WebDAV cloud on your local network. File and folder import uses the
system file picker / Storage Access Framework, so the app can access only
what you select.

## Deleting your data

You can delete notes and attachments inside the app at any time, export
everything before doing so, and remove all local data by uninstalling the
app. Data synchronized to a server or WebDAV cloud must be deleted there, by
its operator.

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
