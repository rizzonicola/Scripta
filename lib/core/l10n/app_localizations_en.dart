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
  String get deleteFolderConfirmation =>
      'Are you sure you want to delete this folder and its subfolders?';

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
  String get modeReadOnly => 'Read-Only Mode';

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
  String get accountServerSection => 'ACCOUNT & SERVER BACKEND';

  @override
  String get syncTogglesSection => 'SYNC TOGGLES (SYNCHRONIZATION TRIGGERS)';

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
  String get syncOnAppLifecycle => 'On Close / Background (App Lifecycle)';

  @override
  String get syncOnAppLifecycleDesc =>
      'Send changes to server when app is paused, backgrounded, or closed';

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
      'This server is reached over http:// on your local network or VPN: your password, access token and notes travel unencrypted and can be read by anyone on the same network. Only continue on a network you trust.';

  @override
  String get lanHttpConfirmAction => 'Connect anyway';

  @override
  String get disconnect => 'Disconnect';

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
    return 'Signing in with a different account or server will delete $notes notes, $folders folders and $attachments attachments from this device. $unsynced unsynced changes would be lost permanently. Cancel to keep everything as it is.';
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
    return 'The server reports a much smaller archive than this device. Applying it would delete $notes notes, $folders folders and $attachments attachments from this device. Sync is paused and local data is kept until you decide.';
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
  String get syncErrorInvalidResponse =>
      'Invalid server response (malformed JSON)';

  @override
  String get syncErrorInvalidResponseShort => 'Invalid server response';

  @override
  String get syncErrorUrlScheme =>
      'Invalid server URL: use https:// (or http:// on a private local network)';

  @override
  String get syncErrorUrlComponents =>
      'Invalid server URL: do not include credentials, query or fragments';

  @override
  String get syncErrorUrlInsecure =>
      'Insecure URL: use https:// (http is allowed only for localhost or a private local network)';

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
