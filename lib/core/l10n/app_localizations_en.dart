// ignore_for_file: deprecated_member_use

// ignore: unused_import
import 'package:intl/intl.dart' as intl;

import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for English (`en`).
class AppLocalizationsEn extends AppLocalizations {
  AppLocalizationsEn([String locale = 'en']) : super(locale);

  @override
  String get appName => 'Scripta';

  @override
  String get allNotes => 'All Notes';

  @override
  String get folders => 'Folders';

  @override
  String get newFolder => 'New Folder';

  @override
  String get newSubfolder => 'New Subfolder';

  @override
  String get folderName => 'Folder Name';

  @override
  String get renameFolder => 'Rename Folder';

  @override
  String get deleteFolder => 'Delete Folder';

  @override
  String deleteFolderConfirmationWithCounts(
    String name,
    int notes,
    int attachments,
  ) {
    return 'Delete “$name”? $notes notes and $attachments attachments in this folder and its subfolders will also be deleted on this and your other devices. This cannot be undone.';
  }

  @override
  String get cancel => 'Cancel';

  @override
  String get confirm => 'Confirm';

  @override
  String get save => 'Save';

  @override
  String get saveErrorTitle => 'Couldn\'t save changes';

  @override
  String get saveErrorBody =>
      'Changes are still in memory. Retrying automatically.';

  @override
  String get retry => 'Retry';

  @override
  String get searchNotes => 'Search notes...';

  @override
  String get newNote => 'New Note';

  @override
  String get noNotes => 'No notes yet';

  @override
  String get noNotesFound => 'No notes match your search';

  @override
  String get createFirstNote => 'Create your first note to get started';

  @override
  String get untitledNote => 'Untitled Note';

  @override
  String get writeMarkdownHere => 'Start writing markdown here...';

  @override
  String get readOnly => 'Read Only';

  @override
  String get edit => 'Edit';

  @override
  String get focusMode => 'Focus Mode';

  @override
  String get exitFocusMode => 'Exit Focus Mode';

  @override
  String get undo => 'Undo';

  @override
  String get redo => 'Redo';

  @override
  String get bold => 'Bold';

  @override
  String get italic => 'Italic';

  @override
  String get heading1 => 'Heading 1';

  @override
  String get heading2 => 'Heading 2';

  @override
  String get heading3 => 'Heading 3';

  @override
  String get bulletList => 'Bullet List';

  @override
  String get numberedList => 'Numbered List';

  @override
  String get table => 'Table';

  @override
  String get link => 'Link';

  @override
  String get codeBlock => 'Code Block';

  @override
  String get codeCopied => 'Copied!';

  @override
  String get taskList => 'Task List';

  @override
  String get settings => 'Settings';

  @override
  String get theme => 'Theme';

  @override
  String get themeSystem => 'System Default';

  @override
  String get themeLight => 'Light';

  @override
  String get themeDark => 'Dark';

  @override
  String get themePalette => 'Color Theme';

  @override
  String get sortBy => 'Sort by';

  @override
  String get sortUpdatedDesc => 'Last modified (Newest first)';

  @override
  String get sortUpdatedAsc => 'Last modified (Oldest first)';

  @override
  String get sortCreatedDesc => 'Date created (Newest first)';

  @override
  String get sortCreatedAsc => 'Date created (Oldest first)';

  @override
  String get sortTitleAsc => 'Title (A to Z)';

  @override
  String get sortTitleDesc => 'Title (Z to A)';

  @override
  String get sortCustom => 'Custom (Drag & Drop)';

  @override
  String get language => 'Language';

  @override
  String get languageSystem => 'System Default';

  @override
  String get languageEn => 'English';

  @override
  String get languageIt => 'Italiano';

  @override
  String get languageFr => 'Français';

  @override
  String get typography => 'Typography';

  @override
  String get fontFamily => 'Font Family';

  @override
  String get applyFontToInterface => 'Apply to the entire interface';

  @override
  String get applyFontToInterfaceDescription =>
      'When off, only the editor uses the selected font; the interface stays in Inter.';

  @override
  String get fontSize => 'Font Size';

  @override
  String get lineHeight => 'Line Spacing';

  @override
  String get hapticFeedback => 'Haptic Feedback';

  @override
  String get about => 'About & Credits';

  @override
  String get aboutDescription =>
      'Scripta is a minimal, distraction-free markdown note-taking tool built for elegance and flow.';

  @override
  String get openSourceLicenses => 'Open Source Licenses';

  @override
  String get version => 'Version';

  @override
  String get onboardingWelcomeTitle => 'Welcome to Scripta';

  @override
  String get onboardingWelcomeDesc =>
      'A modern, distraction-free workspace designed exclusively for pure Markdown writing.';

  @override
  String get onboardingDualTitle => 'Dual Mode Power';

  @override
  String get onboardingDualDesc =>
      'Switch seamlessly between distraction-free Editing and beautifully rendered Read-Only preview with selectable text and copyable code blocks.';

  @override
  String get onboardingFocusTitle => 'Distraction-Free Focus';

  @override
  String get onboardingFocusDesc =>
      'One tap hides all sidebars, toolbars, and chrome so you can immerse fully in your thoughts.';

  @override
  String get onboardingFoldersTitle => 'Organized Hierarchy';

  @override
  String get onboardingFoldersDesc =>
      'Structure your knowledge with unlimited nested folders, custom note ordering, and instant search.';

  @override
  String get getStarted => 'Get Started';

  @override
  String get next => 'Next';

  @override
  String get skip => 'Skip';

  @override
  String get delete => 'Delete';

  @override
  String get deleteNoteConfirmationTitle => 'Delete Note';

  @override
  String get deleteNoteConfirmation =>
      'Are you sure you want to delete this note? This action cannot be undone.';

  @override
  String get accountServerSection => 'SYNCHRONIZATION';

  @override
  String get syncTogglesSection => 'SYNC TRIGGERS';

  @override
  String get syncSecuritySection => 'SECURITY';

  @override
  String get manualSync => 'Manual Synchronization';

  @override
  String get manualSyncDesc =>
      'Trigger immediate bidirectional synchronization';

  @override
  String get syncNow => 'Sync Now';

  @override
  String get syncOnAppLaunch => 'On App Launch';

  @override
  String get syncOnAppLaunchDesc =>
      'Fetch latest notes and preferences when opening the app';

  @override
  String get syncOnAppLifecycle => 'On Close / Background';

  @override
  String get syncOnAppLifecycleDesc =>
      'Sync changes when the app is paused, backgrounded, or closed';

  @override
  String get syncOnNoteSwitch => 'On Editor Close / Note Switch';

  @override
  String get syncOnNoteSwitchDesc =>
      'Sync as soon as you switch notes or leave the editor';

  @override
  String get syncOnInactivity => 'Automatic on Inactivity (Debounce)';

  @override
  String get syncOnInactivityDesc =>
      'Automatically sync after an idle interval while typing';

  @override
  String get inactivityInterval => 'Inactivity Interval';

  @override
  String get seconds => 'seconds';

  @override
  String get inactivityMinDefault => 'Minimum: 10s • Default: 30s';

  @override
  String get syncOrdering => 'Sync ordering';

  @override
  String get syncOrderingDesc =>
      'Keep folder order, manual note order and sort criteria aligned across your devices';

  @override
  String get deleteOrderingData => 'Delete positioning data';

  @override
  String get deleteOrderingDataConfirmTitle => 'Delete positioning data?';

  @override
  String get deleteOrderingDataConfirmMessage =>
      'Folder and note order and sort criteria will be reset on every device connected to this account.';

  @override
  String get deleteOrderingDataAction => 'Delete data';

  @override
  String get orderingDataDeleted => 'Positioning data deleted';

  @override
  String get orderingResetFailed => 'Could not delete positioning data';

  @override
  String get orderingResetSyncOrderingOff =>
      'Turn ordering sync back on to delete positioning data';

  @override
  String get quotaExceededTitle => 'Sync suspended';

  @override
  String get quotaExceededMessage =>
      'Your account storage is full. Changes stay on this device and will sync once you free up space or the administrator increases the quota.';

  @override
  String get quotaExceededSnack =>
      'Sync suspended: account storage quota reached.';

  @override
  String get storageUsageLabel => 'Storage used';

  @override
  String get serverUrlLabel => 'Backend Server URL';

  @override
  String get usernameLabel => 'Username';

  @override
  String get passwordLabel => 'Password';

  @override
  String get connectLogin => 'Login / Connect to Server';

  @override
  String get lanHttpWarningTitle =>
      'Unencrypted connection on the local network or VPN';

  @override
  String get lanHttpWarningMessage =>
      'This server is reached over http:// on your local network or VPN: your password, access token, notes and attachments travel unencrypted and can be read or changed by anyone on the same network. Only continue on a network you trust.';

  @override
  String get lanHttpConfirmAction => 'Connect anyway';

  @override
  String get publicHttpWarningTitle =>
      'Unencrypted HTTP: this may be the public internet';

  @override
  String get publicHttpWarningMessage =>
      'This address is a server name or public address reached over http://, not a local-network address: it may be on the public internet. Your password, access token, notes and attachments travel in clear text and can be read, copied or changed by anyone on the path, with no guarantee of the server identity. Use https:// whenever possible.';

  @override
  String get blockUnencryptedHttpTitle =>
      'Block unencrypted HTTP to server names and public addresses';

  @override
  String get blockUnencryptedHttpOnDesc =>
      'On: http:// to server names and public addresses is blocked for every address, present and future, for the Scripta server and WebDAV alike, until you turn this off. Only https://, loopback and numeric private local or VPN addresses (and local names such as nas.local, nas.home.arpa and nas.ts.net) stay allowed; unencrypted local http:// still shows warnings.';

  @override
  String get blockUnencryptedHttpOffDesc =>
      'Off: http:// is also allowed to server names and public addresses on the public internet, for every address, present and future, for the Scripta server and WebDAV alike, until you turn this back on. Credentials, notes and attachments can travel in clear text. Turn this back on unless you fully accept that risk.';

  @override
  String get blockUnencryptedHttpOffWarningTitle =>
      'Protection off: unencrypted HTTP to the public internet allowed';

  @override
  String get blockUnencryptedHttpOffWarningMessage =>
      'http:// to server names and public addresses is allowed for the Scripta server and WebDAV. Passwords, app passwords, access tokens, notes and attachments can travel in clear text over the internet and be read, copied or changed by anyone on the path, with no guarantee of the server identity. This stays off until you turn it back on.';

  @override
  String get blockUnencryptedHttpDisableTitle =>
      'Allow unencrypted HTTP to server names and public addresses?';

  @override
  String get blockUnencryptedHttpDisableClearTextTitle =>
      'Credentials, notes and attachments in clear text on the internet';

  @override
  String get blockUnencryptedHttpDisableClearTextMessage =>
      'Your password, app password and access token, together with your notes and attachments, travel unencrypted. Anyone on the path can read, copy and change them.';

  @override
  String get blockUnencryptedHttpDisableImpersonationTitle =>
      'No guarantee of the server identity';

  @override
  String get blockUnencryptedHttpDisableImpersonationMessage =>
      'A fake server or a DNS redirect can impersonate your server, collect your credentials and feed Scripta altered data.';

  @override
  String get blockUnencryptedHttpDisableScopeTitle =>
      'Both transports, every address, until you turn it back on';

  @override
  String get blockUnencryptedHttpDisableScopeMessage =>
      'Scripta server and WebDAV: every http:// connection, present and future. Turning it off again will ask for this confirmation again.';

  @override
  String get blockUnencryptedHttpDisableRedirectTitle =>
      'A redirect to https:// does not protect you';

  @override
  String get blockUnencryptedHttpDisableRedirectMessage =>
      'The first http:// request has already been sent in clear text, credentials included.';

  @override
  String get blockUnencryptedHttpDisableAction =>
      'Turn off and allow public HTTP';

  @override
  String get blockUnencryptedHttpDisableDetailTitle => 'Also worth knowing';

  @override
  String blockUnencryptedHttpDisableActionWait(int seconds) {
    return 'Turn off and allow public HTTP (${seconds}s)';
  }

  @override
  String get blockUnencryptedHttpDisableWaitSemantics =>
      'Turn off and allow public HTTP. Wait 5 seconds: read the warnings, then confirm.';

  @override
  String get blockUnencryptedHttpDisableReadySemantics =>
      'Wait finished: Turn off and allow public HTTP is now available.';

  @override
  String get blockUnencryptedHttpDisablePersistFailed =>
      'Could not save this change, so the protection stays on. Try again.';

  @override
  String get blockUnencryptedHttpEnablePersistFailed =>
      'The protection is on for now, but this change could not be saved and may revert when the app restarts. Turn it off and on again to retry.';

  @override
  String get httpBlockedBySettingHintTitle =>
      'Blocked: http:// to a server name or public address';

  @override
  String get httpBlockedBySettingHintMessage =>
      'The “Block unencrypted HTTP to server names and public addresses” setting is on, so this address will be refused. Use https:// or a numeric private local address, or turn that setting off in the Security section below — only if you accept credentials, notes and attachments travelling in clear text over the internet.';

  @override
  String get httpAmbiguousFormTitle => 'This address form is always rejected';

  @override
  String get httpAmbiguousFormMessage =>
      'This http:// address uses an ambiguous numeric or invalid host form (for example 3232235521 or 192.168.001.1) that different systems can read as different addresses. Scripta always rejects it, even with the security setting off. Use https://, a server name, or a canonical numeric address such as 192.168.1.1.';

  @override
  String get connectedHttpBlockedTitle =>
      'Connection blocked by the “Block unencrypted HTTP to server names and public addresses” setting';

  @override
  String get connectedHttpBlockedMessage =>
      'This connection uses http:// to a server name or public address, so sync is stopped while that setting is on. Use https://, or turn the setting off in the Security section below only if you accept credentials, notes and attachments travelling in clear text over the internet.';

  @override
  String get syncErrorHttpBlockedBySetting =>
      'Connection blocked: http:// to a server name or public address is blocked by the “Block unencrypted HTTP to server names and public addresses” setting. Use https:// or a numeric private local address, or turn that setting off in sync settings.';

  @override
  String get webdav_connect_error_httpBlockedBySetting =>
      'Connection blocked: http:// to a server name or public address is blocked by the “Block unencrypted HTTP to server names and public addresses” setting. Use https:// or a numeric private local address, or turn that setting off in sync settings.';

  @override
  String get disconnect => 'Disconnect';

  @override
  String get notConnected => 'Not connected';

  @override
  String get transportBackend => 'Scripta Server';

  @override
  String get transportWebDav => 'WebDAV';

  @override
  String get transportBackendDesc => 'Your dedicated Scripta server';

  @override
  String get transportWebDavDesc =>
      'Nextcloud or another cloud of yours (WebDAV)';

  @override
  String get transportBackendChip => 'SCRIPTA SERVER';

  @override
  String get transportWebDavChip => 'WEBDAV';

  @override
  String get cloudAddressLabel => 'Your cloud address';

  @override
  String get cloudAddressHelper =>
      'Paste your Nextcloud address: we handle the rest.';

  @override
  String get appPasswordLabel => 'App password';

  @override
  String get appPasswordHelpTitle => 'How to create an app password';

  @override
  String get appPasswordHelpSteps =>
      'On Nextcloud: Settings → Personal → Security → Devices & sessions, then create a new app password and paste it here.\n• With two-factor authentication, your main password is rejected: an app password is required.\n• If the app password is shown in groups separated by spaces, paste it as is: spaces are removed automatically.\n• On other WebDAV clouds, create a dedicated app password or sub-account if available.';

  @override
  String get webdavAdvancedOptions => 'Advanced options';

  @override
  String get webdavFolderLabel => 'Folder name';

  @override
  String get webdavFolderHelper =>
      'Dedicated folder for Scripta notes in your cloud.';

  @override
  String get webdavConnectAction => 'Connect and sync';

  @override
  String get webdavCheckingPhase => 'Connecting and checking the folder…';

  @override
  String get webdavSyncingPhase => 'Syncing…';

  @override
  String get webdavPlainNotesNotice =>
      'Notes are stored unencrypted in your cloud folder';

  @override
  String get webdavDisconnectTitle => 'Disconnect WebDAV?';

  @override
  String get webdavDisconnectMessage =>
      'Your notes stay untouched on this device and in your cloud folder. Scripta only forgets the credentials for this connection.';

  @override
  String get webdavDisconnectFailed =>
      'Disconnect failed: the WebDAV credentials were not removed. Try again.';

  @override
  String get webdavLanHttpWarningTitle =>
      'Unencrypted connection on the local network or VPN';

  @override
  String get webdavLanHttpWarningMessage =>
      'This cloud is reached over http:// on your local network or VPN: your app password, notes and attachments travel unencrypted and can be read or changed by anyone on the same network. Only continue on a network you trust, and use a dedicated app password you can revoke.';

  @override
  String get webdavPublicHttpWarningTitle =>
      'Unencrypted HTTP: this may be the public internet';

  @override
  String get webdavPublicHttpWarningMessage =>
      'This address is a server name or public address reached over http://, not a local-network address: it may be on the public internet. Your app password, notes and attachments travel in clear text and can be read, copied or changed by anyone on the path, with no guarantee of the server identity. Use https:// whenever possible, and use a dedicated app password you can revoke.';

  @override
  String get webdavCredentialConfirmTitle => 'Send credentials to this host?';

  @override
  String webdavCredentialConfirmMessage(String host, String folder) {
    return 'Your username and app password will be sent only to $host, for the “$folder” folder. Use a dedicated app password for Scripta, so you can revoke it at any time without changing your main password.';
  }

  @override
  String get webdavSendCredentialsAction => 'Send and check';

  @override
  String get webdavPreviewTitle => 'First sync preview';

  @override
  String webdavPreviewCounts(int local, int remote) {
    return 'Notes on this device: $local.\nNotes already in the cloud folder: $remote.\nThey will be merged: nothing is overwritten silently.';
  }

  @override
  String webdavPreviewRemoteTotals(
    int notes,
    String noteBytes,
    int attachments,
    String attachmentBytes,
  ) {
    return 'Remote library: $notes notes ($noteBytes), $attachments attachments ($attachmentBytes).';
  }

  @override
  String webdavPreviewRemoteEmpty(int local) {
    return 'The cloud folder is empty.\nNotes to upload from this device: $local.';
  }

  @override
  String get webdavPreviewUnknownFiles =>
      'The folder also contains files that are not Scripta notes. A dedicated folder is recommended; those files will be left untouched.';

  @override
  String get webdavPreviewVaultMismatch =>
      'This folder belongs to a different Scripta library. Connecting may require replacing the local library: you will be asked to confirm before anything is deleted.';

  @override
  String get webdavPreviewAccountSwitch =>
      'This is a different account or cloud than the one used before on this device. You will be asked to confirm before any local data is deleted.';

  @override
  String get webdavPreviewMemoryOnly =>
      'Credentials cannot be stored securely on this device: they will be kept in memory only and you will need to enter them again after restarting the app.';

  @override
  String get webdavConnectedSuccess =>
      'WebDAV connected: synchronization completed.';

  @override
  String get requiredField => 'Required field';

  @override
  String get webdavAddressInvalid =>
      'Enter a valid cloud address starting with https:// or http://.';

  @override
  String get webdavAddressComponentsInvalid =>
      'Remove credentials, query parameters and fragments from the cloud address.';

  @override
  String get webdavAddressInsecure =>
      'Insecure cloud address: use https:// for this address. http:// to server names and public addresses is blocked while the “Block unencrypted HTTP to server names and public addresses” setting is on, and ambiguous address forms are refused even when it is off.';

  @override
  String get webdavUsernameInvalid =>
      'Enter a valid username, without slashes or control characters.';

  @override
  String get webdavFolderInvalid =>
      'Enter a single folder name, without slashes or a trailing dot.';

  @override
  String webdavPreviewFolderWillBeCreated(String folder) {
    return 'Folder to create in your cloud: “$folder”.';
  }

  @override
  String get webdavPreviewManifestRecovered =>
      'The main Scripta manifest could not be read, so the previous valid copy will be used.';

  @override
  String webdavPreviewQuota(String used, String available) {
    return 'Cloud storage declared by the server — used: $used; available: $available.';
  }

  @override
  String webdavPreviewQuotaUsed(String used) {
    return 'Cloud storage declared by the server — used: $used.';
  }

  @override
  String webdavPreviewQuotaAvailable(String available) {
    return 'Cloud storage declared by the server — available: $available.';
  }

  @override
  String get webdavConnectStillWorking =>
      'Still working… This can take a while on a slow connection. Keep Scripta open; cancelling is not available while this check is running.';

  @override
  String get backendDisconnectTitle => 'Disconnect from the Scripta server?';

  @override
  String get backendDisconnectMessage =>
      'Your notes stay on this device. Scripta will close this session and forget its credentials; you will need to sign in again to reconnect.';

  @override
  String get webdavQuotaExceededMessage =>
      'The storage space declared by your cloud is full. Changes stay on this device and will sync once space is available again.';

  @override
  String get webdavMemoryOnlyNotice =>
      'Credentials are kept in memory only on this device: you will need to enter them again after restarting the app.';

  @override
  String get syncCancelledLocalDataKept =>
      'Connection cancelled: local data kept.';

  @override
  String get syncCompletedWithPending =>
      'Synchronized, with some items still pending.';

  @override
  String get syncFullResyncKept =>
      'Sync suspended: local data kept. The server reports a much smaller archive than this device.';

  @override
  String get syncRejectedGeneric =>
      'Sync failed: some items are not valid for the server.';

  @override
  String get syncLocalError => 'Sync failed: local database error.';

  @override
  String get syncServerError => 'Sync failed: server error.';

  @override
  String get showPassword => 'Show password';

  @override
  String get hidePassword => 'Hide password';

  @override
  String get webdav_error_invalidConfig =>
      'Invalid WebDAV configuration: check address, username and folder.';

  @override
  String get webdav_error_authentication =>
      'WebDAV credentials rejected: check username and app password. With two-factor authentication an app password is required.';

  @override
  String get webdav_error_forbidden =>
      'WebDAV access denied: insufficient permissions or read-only folder.';

  @override
  String get webdav_error_notFound =>
      'WebDAV folder not found: check address and folder.';

  @override
  String get webdav_error_notWebDav =>
      'The server does not seem to offer WebDAV at this address.';

  @override
  String get webdav_error_parentMissing =>
      'Incomplete WebDAV path: a parent folder is missing.';

  @override
  String get webdav_error_preconditionFailed =>
      'Sync failed: the remote library changed during the round, try again.';

  @override
  String get webdav_error_locked =>
      'Sync failed: resource locked by the server, try again shortly.';

  @override
  String get webdav_error_tooLarge =>
      'A file is too large for the WebDAV server.';

  @override
  String get webdav_error_rateLimited =>
      'Sync failed: request limit reached, try again shortly.';

  @override
  String get webdav_error_quotaExceeded =>
      'Sync suspended: storage space exhausted in the cloud folder.';

  @override
  String get webdav_error_redirect =>
      'The WebDAV address changed (redirect): reconfigure the connection with the new address.';

  @override
  String get webdav_error_serverError =>
      'Sync failed: server temporarily busy.';

  @override
  String get webdav_error_httpError => 'Sync failed: WebDAV server error.';

  @override
  String get webdav_error_network => 'Sync failed: server unreachable.';

  @override
  String get webdav_error_tls =>
      'Secure connection failed: server certificate invalid or unverifiable.';

  @override
  String get webdav_error_digestOnly =>
      'The server only offers Digest authentication, which is not supported: Basic with an app password is required.';

  @override
  String get webdav_error_localError =>
      'Sync failed: local error while transferring a file.';

  @override
  String get webdav_error_timeout =>
      'Sync failed: timed out while connecting to the server.';

  @override
  String get webdav_error_invalidResponse =>
      'Sync failed: invalid server response.';

  @override
  String get webdav_error_unsupportedFormat =>
      'The remote library uses a newer format: update Scripta to sync it.';

  @override
  String get webdav_error_checksumMismatch =>
      'Sync suspended: remote data corrupted or incomplete. Local data kept.';

  @override
  String get webdav_error_validation =>
      'Sync suspended: invalid remote data. Local data kept.';

  @override
  String get webdav_error_internal => 'Sync failed: internal error.';

  @override
  String get webdav_connect_error_manifestMissingWithFiles =>
      'Sync suspended: the folder contains files but the Scripta manifest is missing. Local data kept.';

  @override
  String get webdav_connect_error_manifestUnreadable =>
      'Sync suspended: remote manifest unreadable. Local data kept.';

  @override
  String get webdav_connect_error_vaultMismatch =>
      'Sync suspended: the folder contains a different library than this device.';

  @override
  String get webdav_connect_error_confirmationRequired =>
      'Connection cancelled: confirmation required.';

  @override
  String get webdav_connect_error_accountSwitchConfirmationRequired =>
      'Sync paused: the saved account does not match the local data. Reconnect to confirm.';

  @override
  String get webdav_connect_error_localNetworkPermissionDenied =>
      'Local network access denied. Allow Scripta to access devices on your local network (Settings, Apps, Scripta, Permissions, Nearby devices) to reach a WebDAV server on your LAN.';

  @override
  String get webdav_connect_error_localStateUnreadable =>
      'Sync suspended to protect your data: the local sync state for this connection is unreadable or was written by a newer version of Scripta. Nothing was adopted or deleted automatically.';

  @override
  String get webdav_connect_error_localStateInconsistent =>
      'Sync suspended to protect your data: the local sync state for this connection is incomplete. Nothing was adopted or deleted automatically.';

  @override
  String get webdav_connect_error_remoteStateRegressed =>
      'Sync suspended to protect your data: the library in the cloud folder looks older than, or different from, the one this device last synced with (for example after a server restore from backup). Nothing was adopted or deleted automatically.';

  @override
  String get webdavStateRecoveryTitle => 'Recover sync state';

  @override
  String get webdavStateRecoveryMessage =>
      'You can reset only this device\'s sync state for this connection and sync again as if it were the first time. Your notes and attachments are not deleted.';

  @override
  String get webdavStateRecoveryAction => 'Reset sync state and retry';

  @override
  String get webdavStateRecoveryConfirmTitle => 'Reset the local sync state?';

  @override
  String get webdavStateRecoveryConfirmMessage =>
      'Only the sync state stored on this device for this connection will be reset. Notes and attachments on this device and in the cloud folder are not deleted.\n\nThe next sync will merge both sides as a first sync: conflict copies may be created, and items deleted elsewhere may reappear. If the merge would delete many items, Scripta will still ask for confirmation first.';

  @override
  String get webdavStateRecoveryConfirmAction => 'Reset sync state';

  @override
  String get logoutAllDevices => 'Sign out of all devices';

  @override
  String get logoutAllDevicesConfirmTitle => 'Sign out of all devices?';

  @override
  String get logoutAllDevicesConfirmMessage =>
      'You\'ll be signed out on every device, including this one. You\'ll need to sign in again.';

  @override
  String get logoutAllDevicesConfirmAction => 'Sign out everywhere';

  @override
  String get logoutAllDevicesSuccess => 'Signed out of all devices.';

  @override
  String get logoutAllDevicesFailed =>
      'Local session closed, but the other sessions couldn\'t be revoked.';

  @override
  String get lastSync => 'Last sync';

  @override
  String get never => 'Never';

  @override
  String get online => 'Online';

  @override
  String get offline => 'Offline';

  @override
  String get syncing => 'Syncing...';

  @override
  String get syncSuccess => 'Synchronization completed successfully!';

  @override
  String get syncFailed => 'Synchronization failed (check connection)';

  @override
  String get loginSuccess => 'Signed in';

  @override
  String get accountSwitchWipeTitle => 'Delete local data and sign in?';

  @override
  String accountSwitchWipeMessage(
    int notes,
    int folders,
    int attachments,
    int unsynced,
  ) {
    return 'Signing in with a different account or server will delete local data from this device.\nNotes to delete: $notes.\nFolders to delete: $folders.\nAttachments to delete: $attachments.\nUnsynced changes that would be lost permanently: $unsynced.\nCancel to keep everything as it is.';
  }

  @override
  String get accountSwitchWipeAction => 'Delete and sign in';

  @override
  String get loginCancelledLocalDataKept =>
      'Sign-in cancelled: local data kept.';

  @override
  String get fullResyncConfirmTitle =>
      'Server archive much smaller than local data';

  @override
  String fullResyncConfirmMessage(int notes, int folders, int attachments) {
    return 'The server reports a much smaller archive than this device. Sync is paused and local data is kept until you decide.\nNotes that applying it would delete from this device: $notes.\nFolders: $folders.\nAttachments: $attachments.';
  }

  @override
  String get fullResyncAcceptAction => 'Apply and delete';

  @override
  String get fullResyncKeepLocalAction => 'Keep local data';

  @override
  String get syncErrorConnection => 'Unable to connect to the server';

  @override
  String get syncErrorConnectionHint =>
      'Unable to connect to the server. Check your connection and try again.';

  @override
  String get syncErrorLocalNetworkPermission =>
      'Local network access denied. Allow Scripta to access devices on your local network (Settings, Apps, Scripta, Permissions, Nearby devices) to reach a server on your LAN.';

  @override
  String get syncErrorInvalidResponse =>
      'Invalid server response (malformed JSON)';

  @override
  String get syncErrorInvalidResponseShort => 'Invalid server response';

  @override
  String get syncErrorUrlScheme =>
      'Invalid server URL: it must start with https:// or http:// and name a server';

  @override
  String get syncErrorUrlComponents =>
      'Invalid server URL: do not include credentials, query or fragments';

  @override
  String get syncErrorUrlInsecure =>
      'Insecure URL: use https://. http:// to server names and public addresses is blocked while the “Block unencrypted HTTP to server names and public addresses” setting is on, and ambiguous address forms are refused even when it is off.';

  @override
  String get syncErrorAuthTimeout => 'Timed out while connecting to the server';

  @override
  String get syncErrorAuth => 'Authentication error';

  @override
  String get syncErrorInvalidCredentials => 'Invalid credentials';

  @override
  String get syncErrorAccountBlocked =>
      'Account blocked by the administrator. Contact support.';

  @override
  String get syncErrorTooManyAttempts =>
      'Too many login attempts. Wait a few minutes and try again.';

  @override
  String get syncErrorRefreshTimeout => 'Timed out while renewing the session';

  @override
  String get syncErrorRefreshFailed => 'Unable to renew the session';

  @override
  String get syncErrorSettingsDownload => 'Unable to download remote settings';

  @override
  String get syncErrorSettingsUpdate => 'Unable to update user settings';

  @override
  String get syncErrorSessionExpired => 'Session expired or unauthorized';

  @override
  String get syncErrorForbidden => 'Access denied by the server';

  @override
  String get syncErrorRateLimited =>
      'Synchronization temporarily rate-limited. Try again shortly.';

  @override
  String get syncErrorServerBusy =>
      'Server temporarily busy, please try again shortly';

  @override
  String syncErrorRejected(int count) {
    return 'Synchronization rejected by the server ($count invalid items)';
  }

  @override
  String get syncErrorSyncFailed => 'Error during synchronization';

  @override
  String get syncErrorOrderingReset => 'Unable to delete positioning data';

  @override
  String get fillRequiredFields => 'Please fill in all required fields';

  @override
  String get licenseGpl => 'GPL 3.0 License';

  @override
  String get openSourceTech => 'Open Source Libraries & Technologies:';

  @override
  String get creditFlutter =>
      'Flutter and Dart SDK, flutter_localizations, intl and path';

  @override
  String get creditDrift =>
      'sqflite + sqflite_common_ffi local SQLite database';

  @override
  String get creditSecureStorage =>
      'flutter_secure_storage on Keystore/Keychain for JWT tokens';

  @override
  String get creditRiverpod =>
      'flutter_riverpod for reactive state and dependency injection';

  @override
  String get creditMarkdown =>
      'flutter_md and flutter_math_fork for Markdown, GFM and math';

  @override
  String get creditStorage =>
      'shared_preferences and path_provider for preferences and local files';

  @override
  String get creditFonts => 'Inter and JetBrains Mono bundled fonts (SIL OFL)';

  @override
  String get creditSyncArchive =>
      'http, archive and file_picker for REST APIs, ZIP and files';

  @override
  String get creditUtility =>
      'uuid and url_launcher for identifiers and external links';

  @override
  String get replayTutorial => 'Replay Initial Tutorial';

  @override
  String get githubRepo => 'GitHub Repository';

  @override
  String get searchInNote => 'Search in note...';

  @override
  String get previousMatch => 'Previous match';

  @override
  String get nextMatch => 'Next match';

  @override
  String get closeSearch => 'Close search';

  @override
  String get noMatchesFound => 'No matches';

  @override
  String get back => 'Back';

  @override
  String get readingEmptyTitle => 'Nothing to read yet';

  @override
  String get readingEmptyHint =>
      'This note is empty. Switch to Edit to start writing.';

  @override
  String get readingEmptyAction => 'Edit note';

  @override
  String get readingOutline => 'Outline';

  @override
  String get readingBackToTop => 'Back to top';

  @override
  String get texSyntaxError => 'TeX syntax error';

  @override
  String get copyLatex => 'Copy LaTeX';

  @override
  String get latexCopied => 'LaTeX copied';

  @override
  String updatedOn(String date) {
    return 'Updated $date';
  }

  @override
  String noteStats(int words, int minutes) {
    return '$words words · $minutes min';
  }
}
