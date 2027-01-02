// ignore_for_file: deprecated_member_use
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show GlobalMaterialLocalizations;
import 'package:intl/intl.dart' as intl;

import 'app_localizations_en.dart';
import 'app_localizations_fr.dart';
import 'app_localizations_it.dart';

// ignore_for_file: type=lint

/// Callers can lookup localized strings with an instance of AppLocalizations
/// returned by `AppLocalizations.of(context)`.
///
/// Applications need to include `AppLocalizations.delegate()` in their app's
/// `localizationDelegates` list, and the locales they support in the app's
/// `supportedLocales` list. For example:
///
/// ```dart
/// import 'l10n/app_localizations.dart';
///
/// return MaterialApp(
///   localizationsDelegates: AppLocalizations.localizationsDelegates,
///   supportedLocales: AppLocalizations.supportedLocales,
///   home: MyApplicationHome(),
/// );
/// ```
///
/// ## Update pubspec.yaml
///
/// Please make sure to update your pubspec.yaml to include the following
/// packages:
///
/// ```yaml
/// dependencies:
///   # Internationalization support.
///   flutter_localizations:
///     sdk: flutter
///   intl: any # Use the pinned version from flutter_localizations
///
///   # Rest of dependencies
/// ```
///
/// ## iOS Applications
///
/// iOS applications define key application metadata, including supported
/// locales, in an Info.plist file that is built into the application bundle.
/// To configure the locales supported by your app, you’ll need to edit this
/// file.
///
/// First, open your project’s ios/Runner.xcworkspace Xcode workspace file.
/// Then, in the Project Navigator, open the Info.plist file under the Runner
/// project’s Runner folder.
///
/// Next, select the Information Property List item, select Add Item from the
/// Editor menu, then select Localizations from the pop-up menu.
///
/// Select and expand the newly-created Localizations item then, for each
/// locale your application supports, add a new item and select the locale
/// you wish to add from the pop-up menu in the Value field. This list should
/// be consistent with the languages listed in the AppLocalizations.supportedLocales
/// property.
abstract class AppLocalizations {
  AppLocalizations(String locale)
    : localeName = intl.Intl.canonicalizedLocale(locale.toString());

  final String localeName;

  static AppLocalizations of(BuildContext context) {
    return Localizations.of<AppLocalizations>(context, AppLocalizations)!;
  }

  static const LocalizationsDelegate<AppLocalizations> delegate =
      _AppLocalizationsDelegate();

  /// A list of this localizations delegate along with the default localizations
  /// delegates.
  ///
  /// Returns a list of localizations delegates containing this delegate along with
  /// GlobalMaterialLocalizations.delegates.
  ///
  /// Additional delegates can be added by appending to this list in
  /// MaterialApp. This list does not have to be used at all if a custom list
  /// of delegates is preferred or required.
  static const List<LocalizationsDelegate<dynamic>> localizationsDelegates =
      <LocalizationsDelegate<dynamic>>[
        delegate,
        ...GlobalMaterialLocalizations.delegates,
      ];

  /// A list of this localizations delegate's supported locales.
  static const List<Locale> supportedLocales = <Locale>[
    Locale('en'),
    Locale('fr'),
    Locale('it'),
  ];

  /// No description provided for @appName.
  ///
  /// In en, this message translates to:
  /// **'Scripta'**
  String get appName;

  /// No description provided for @allNotes.
  ///
  /// In en, this message translates to:
  /// **'All Notes'**
  String get allNotes;

  /// No description provided for @folders.
  ///
  /// In en, this message translates to:
  /// **'Folders'**
  String get folders;

  /// No description provided for @newFolder.
  ///
  /// In en, this message translates to:
  /// **'New Folder'**
  String get newFolder;

  /// No description provided for @newSubfolder.
  ///
  /// In en, this message translates to:
  /// **'New Subfolder'**
  String get newSubfolder;

  /// No description provided for @folderName.
  ///
  /// In en, this message translates to:
  /// **'Folder Name'**
  String get folderName;

  /// No description provided for @renameFolder.
  ///
  /// In en, this message translates to:
  /// **'Rename Folder'**
  String get renameFolder;

  /// No description provided for @deleteFolder.
  ///
  /// In en, this message translates to:
  /// **'Delete Folder'**
  String get deleteFolder;

  /// No description provided for @deleteFolderConfirmationWithCounts.
  ///
  /// In en, this message translates to:
  /// **'Delete “{name}”? {notes} notes and {attachments} attachments in this folder and its subfolders will also be deleted on this and your other devices. This cannot be undone.'**
  String deleteFolderConfirmationWithCounts(
    String name,
    int notes,
    int attachments,
  );

  /// No description provided for @cancel.
  ///
  /// In en, this message translates to:
  /// **'Cancel'**
  String get cancel;

  /// No description provided for @confirm.
  ///
  /// In en, this message translates to:
  /// **'Confirm'**
  String get confirm;

  /// No description provided for @save.
  ///
  /// In en, this message translates to:
  /// **'Save'**
  String get save;

  /// No description provided for @saveErrorTitle.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t save changes'**
  String get saveErrorTitle;

  /// No description provided for @saveErrorBody.
  ///
  /// In en, this message translates to:
  /// **'Changes are still in memory. Retrying automatically.'**
  String get saveErrorBody;

  /// No description provided for @retry.
  ///
  /// In en, this message translates to:
  /// **'Retry'**
  String get retry;

  /// No description provided for @searchNotes.
  ///
  /// In en, this message translates to:
  /// **'Search notes...'**
  String get searchNotes;

  /// No description provided for @newNote.
  ///
  /// In en, this message translates to:
  /// **'New Note'**
  String get newNote;

  /// No description provided for @noNotes.
  ///
  /// In en, this message translates to:
  /// **'No notes yet'**
  String get noNotes;

  /// No description provided for @noNotesFound.
  ///
  /// In en, this message translates to:
  /// **'No notes match your search'**
  String get noNotesFound;

  /// No description provided for @createFirstNote.
  ///
  /// In en, this message translates to:
  /// **'Create your first note to get started'**
  String get createFirstNote;

  /// No description provided for @untitledNote.
  ///
  /// In en, this message translates to:
  /// **'Untitled Note'**
  String get untitledNote;

  /// No description provided for @writeMarkdownHere.
  ///
  /// In en, this message translates to:
  /// **'Start writing markdown here...'**
  String get writeMarkdownHere;

  /// No description provided for @readOnly.
  ///
  /// In en, this message translates to:
  /// **'Read Only'**
  String get readOnly;

  /// No description provided for @edit.
  ///
  /// In en, this message translates to:
  /// **'Edit'**
  String get edit;

  /// No description provided for @focusMode.
  ///
  /// In en, this message translates to:
  /// **'Focus Mode'**
  String get focusMode;

  /// No description provided for @exitFocusMode.
  ///
  /// In en, this message translates to:
  /// **'Exit Focus Mode'**
  String get exitFocusMode;

  /// No description provided for @undo.
  ///
  /// In en, this message translates to:
  /// **'Undo'**
  String get undo;

  /// No description provided for @redo.
  ///
  /// In en, this message translates to:
  /// **'Redo'**
  String get redo;

  /// No description provided for @bold.
  ///
  /// In en, this message translates to:
  /// **'Bold'**
  String get bold;

  /// No description provided for @italic.
  ///
  /// In en, this message translates to:
  /// **'Italic'**
  String get italic;

  /// No description provided for @heading1.
  ///
  /// In en, this message translates to:
  /// **'Heading 1'**
  String get heading1;

  /// No description provided for @heading2.
  ///
  /// In en, this message translates to:
  /// **'Heading 2'**
  String get heading2;

  /// No description provided for @heading3.
  ///
  /// In en, this message translates to:
  /// **'Heading 3'**
  String get heading3;

  /// No description provided for @bulletList.
  ///
  /// In en, this message translates to:
  /// **'Bullet List'**
  String get bulletList;

  /// No description provided for @numberedList.
  ///
  /// In en, this message translates to:
  /// **'Numbered List'**
  String get numberedList;

  /// No description provided for @table.
  ///
  /// In en, this message translates to:
  /// **'Table'**
  String get table;

  /// No description provided for @link.
  ///
  /// In en, this message translates to:
  /// **'Link'**
  String get link;

  /// No description provided for @codeBlock.
  ///
  /// In en, this message translates to:
  /// **'Code Block'**
  String get codeBlock;

  /// No description provided for @codeCopied.
  ///
  /// In en, this message translates to:
  /// **'Copied!'**
  String get codeCopied;

  /// No description provided for @taskList.
  ///
  /// In en, this message translates to:
  /// **'Task List'**
  String get taskList;

  /// No description provided for @settings.
  ///
  /// In en, this message translates to:
  /// **'Settings'**
  String get settings;

  /// No description provided for @theme.
  ///
  /// In en, this message translates to:
  /// **'Theme'**
  String get theme;

  /// No description provided for @themeSystem.
  ///
  /// In en, this message translates to:
  /// **'System Default'**
  String get themeSystem;

  /// No description provided for @themeLight.
  ///
  /// In en, this message translates to:
  /// **'Light'**
  String get themeLight;

  /// No description provided for @themeDark.
  ///
  /// In en, this message translates to:
  /// **'Dark'**
  String get themeDark;

  /// No description provided for @themePalette.
  ///
  /// In en, this message translates to:
  /// **'Color Theme'**
  String get themePalette;

  /// No description provided for @sortBy.
  ///
  /// In en, this message translates to:
  /// **'Sort by'**
  String get sortBy;

  /// No description provided for @sortUpdatedDesc.
  ///
  /// In en, this message translates to:
  /// **'Last modified (Newest first)'**
  String get sortUpdatedDesc;

  /// No description provided for @sortUpdatedAsc.
  ///
  /// In en, this message translates to:
  /// **'Last modified (Oldest first)'**
  String get sortUpdatedAsc;

  /// No description provided for @sortCreatedDesc.
  ///
  /// In en, this message translates to:
  /// **'Date created (Newest first)'**
  String get sortCreatedDesc;

  /// No description provided for @sortCreatedAsc.
  ///
  /// In en, this message translates to:
  /// **'Date created (Oldest first)'**
  String get sortCreatedAsc;

  /// No description provided for @sortTitleAsc.
  ///
  /// In en, this message translates to:
  /// **'Title (A to Z)'**
  String get sortTitleAsc;

  /// No description provided for @sortTitleDesc.
  ///
  /// In en, this message translates to:
  /// **'Title (Z to A)'**
  String get sortTitleDesc;

  /// No description provided for @sortCustom.
  ///
  /// In en, this message translates to:
  /// **'Custom (Drag & Drop)'**
  String get sortCustom;

  /// No description provided for @language.
  ///
  /// In en, this message translates to:
  /// **'Language'**
  String get language;

  /// No description provided for @languageSystem.
  ///
  /// In en, this message translates to:
  /// **'System Default'**
  String get languageSystem;

  /// No description provided for @languageEn.
  ///
  /// In en, this message translates to:
  /// **'English'**
  String get languageEn;

  /// No description provided for @languageIt.
  ///
  /// In en, this message translates to:
  /// **'Italiano'**
  String get languageIt;

  /// No description provided for @languageFr.
  ///
  /// In en, this message translates to:
  /// **'Français'**
  String get languageFr;

  /// No description provided for @typography.
  ///
  /// In en, this message translates to:
  /// **'Typography'**
  String get typography;

  /// No description provided for @fontFamily.
  ///
  /// In en, this message translates to:
  /// **'Font Family'**
  String get fontFamily;

  /// No description provided for @applyFontToInterface.
  ///
  /// In en, this message translates to:
  /// **'Apply to the entire interface'**
  String get applyFontToInterface;

  /// No description provided for @applyFontToInterfaceDescription.
  ///
  /// In en, this message translates to:
  /// **'When off, only the editor uses the selected font; the interface stays in Inter.'**
  String get applyFontToInterfaceDescription;

  /// No description provided for @fontSize.
  ///
  /// In en, this message translates to:
  /// **'Font Size'**
  String get fontSize;

  /// No description provided for @lineHeight.
  ///
  /// In en, this message translates to:
  /// **'Line Spacing'**
  String get lineHeight;

  /// No description provided for @hapticFeedback.
  ///
  /// In en, this message translates to:
  /// **'Haptic Feedback'**
  String get hapticFeedback;

  /// No description provided for @about.
  ///
  /// In en, this message translates to:
  /// **'About & Credits'**
  String get about;

  /// No description provided for @aboutDescription.
  ///
  /// In en, this message translates to:
  /// **'Scripta is a minimal, distraction-free markdown note-taking tool built for elegance and flow.'**
  String get aboutDescription;

  /// No description provided for @openSourceLicenses.
  ///
  /// In en, this message translates to:
  /// **'Open Source Licenses'**
  String get openSourceLicenses;

  /// No description provided for @version.
  ///
  /// In en, this message translates to:
  /// **'Version'**
  String get version;

  /// No description provided for @onboardingWelcomeTitle.
  ///
  /// In en, this message translates to:
  /// **'Welcome to Scripta'**
  String get onboardingWelcomeTitle;

  /// No description provided for @onboardingWelcomeDesc.
  ///
  /// In en, this message translates to:
  /// **'A modern, distraction-free workspace designed exclusively for pure Markdown writing.'**
  String get onboardingWelcomeDesc;

  /// No description provided for @onboardingDualTitle.
  ///
  /// In en, this message translates to:
  /// **'Dual Mode Power'**
  String get onboardingDualTitle;

  /// No description provided for @onboardingDualDesc.
  ///
  /// In en, this message translates to:
  /// **'Switch seamlessly between distraction-free Editing and beautifully rendered Read-Only preview with selectable text and copyable code blocks.'**
  String get onboardingDualDesc;

  /// No description provided for @onboardingFocusTitle.
  ///
  /// In en, this message translates to:
  /// **'Distraction-Free Focus'**
  String get onboardingFocusTitle;

  /// No description provided for @onboardingFocusDesc.
  ///
  /// In en, this message translates to:
  /// **'One tap hides all sidebars, toolbars, and chrome so you can immerse fully in your thoughts.'**
  String get onboardingFocusDesc;

  /// No description provided for @onboardingFoldersTitle.
  ///
  /// In en, this message translates to:
  /// **'Organized Hierarchy'**
  String get onboardingFoldersTitle;

  /// No description provided for @onboardingFoldersDesc.
  ///
  /// In en, this message translates to:
  /// **'Structure your knowledge with unlimited nested folders, custom note ordering, and instant search.'**
  String get onboardingFoldersDesc;

  /// No description provided for @getStarted.
  ///
  /// In en, this message translates to:
  /// **'Get Started'**
  String get getStarted;

  /// No description provided for @next.
  ///
  /// In en, this message translates to:
  /// **'Next'**
  String get next;

  /// No description provided for @skip.
  ///
  /// In en, this message translates to:
  /// **'Skip'**
  String get skip;

  /// No description provided for @delete.
  ///
  /// In en, this message translates to:
  /// **'Delete'**
  String get delete;

  /// No description provided for @deleteNoteConfirmationTitle.
  ///
  /// In en, this message translates to:
  /// **'Delete Note'**
  String get deleteNoteConfirmationTitle;

  /// No description provided for @deleteNoteConfirmation.
  ///
  /// In en, this message translates to:
  /// **'Are you sure you want to delete this note? This action cannot be undone.'**
  String get deleteNoteConfirmation;

  /// No description provided for @accountServerSection.
  ///
  /// In en, this message translates to:
  /// **'SYNCHRONIZATION'**
  String get accountServerSection;

  /// No description provided for @syncTogglesSection.
  ///
  /// In en, this message translates to:
  /// **'SYNC TRIGGERS'**
  String get syncTogglesSection;

  /// No description provided for @syncSecuritySection.
  ///
  /// In en, this message translates to:
  /// **'SECURITY'**
  String get syncSecuritySection;

  /// No description provided for @manualSync.
  ///
  /// In en, this message translates to:
  /// **'Manual Synchronization'**
  String get manualSync;

  /// No description provided for @manualSyncDesc.
  ///
  /// In en, this message translates to:
  /// **'Trigger immediate bidirectional synchronization'**
  String get manualSyncDesc;

  /// No description provided for @syncNow.
  ///
  /// In en, this message translates to:
  /// **'Sync Now'**
  String get syncNow;

  /// No description provided for @syncOnAppLaunch.
  ///
  /// In en, this message translates to:
  /// **'On App Launch'**
  String get syncOnAppLaunch;

  /// No description provided for @syncOnAppLaunchDesc.
  ///
  /// In en, this message translates to:
  /// **'Fetch latest notes and preferences when opening the app'**
  String get syncOnAppLaunchDesc;

  /// No description provided for @syncOnAppLifecycle.
  ///
  /// In en, this message translates to:
  /// **'On Close / Background'**
  String get syncOnAppLifecycle;

  /// No description provided for @syncOnAppLifecycleDesc.
  ///
  /// In en, this message translates to:
  /// **'Sync changes when the app is paused, backgrounded, or closed'**
  String get syncOnAppLifecycleDesc;

  /// No description provided for @syncOnNoteSwitch.
  ///
  /// In en, this message translates to:
  /// **'On Editor Close / Note Switch'**
  String get syncOnNoteSwitch;

  /// No description provided for @syncOnNoteSwitchDesc.
  ///
  /// In en, this message translates to:
  /// **'Sync as soon as you switch notes or leave the editor'**
  String get syncOnNoteSwitchDesc;

  /// No description provided for @syncOnInactivity.
  ///
  /// In en, this message translates to:
  /// **'Automatic on Inactivity (Debounce)'**
  String get syncOnInactivity;

  /// No description provided for @syncOnInactivityDesc.
  ///
  /// In en, this message translates to:
  /// **'Automatically sync after an idle interval while typing'**
  String get syncOnInactivityDesc;

  /// No description provided for @inactivityInterval.
  ///
  /// In en, this message translates to:
  /// **'Inactivity Interval'**
  String get inactivityInterval;

  /// No description provided for @seconds.
  ///
  /// In en, this message translates to:
  /// **'seconds'**
  String get seconds;

  /// No description provided for @inactivityMinDefault.
  ///
  /// In en, this message translates to:
  /// **'Minimum: 10s • Default: 30s'**
  String get inactivityMinDefault;

  /// No description provided for @syncOrdering.
  ///
  /// In en, this message translates to:
  /// **'Sync ordering'**
  String get syncOrdering;

  /// No description provided for @syncOrderingDesc.
  ///
  /// In en, this message translates to:
  /// **'Keep folder order, manual note order and sort criteria aligned across your devices'**
  String get syncOrderingDesc;

  /// No description provided for @deleteOrderingData.
  ///
  /// In en, this message translates to:
  /// **'Delete positioning data'**
  String get deleteOrderingData;

  /// No description provided for @deleteOrderingDataConfirmTitle.
  ///
  /// In en, this message translates to:
  /// **'Delete positioning data?'**
  String get deleteOrderingDataConfirmTitle;

  /// No description provided for @deleteOrderingDataConfirmMessage.
  ///
  /// In en, this message translates to:
  /// **'Folder and note order and sort criteria will be reset on every device connected to this account.'**
  String get deleteOrderingDataConfirmMessage;

  /// No description provided for @deleteOrderingDataAction.
  ///
  /// In en, this message translates to:
  /// **'Delete data'**
  String get deleteOrderingDataAction;

  /// No description provided for @orderingDataDeleted.
  ///
  /// In en, this message translates to:
  /// **'Positioning data deleted'**
  String get orderingDataDeleted;

  /// No description provided for @orderingResetFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not delete positioning data'**
  String get orderingResetFailed;

  /// No description provided for @orderingResetSyncOrderingOff.
  ///
  /// In en, this message translates to:
  /// **'Turn ordering sync back on to delete positioning data'**
  String get orderingResetSyncOrderingOff;

  /// No description provided for @quotaExceededTitle.
  ///
  /// In en, this message translates to:
  /// **'Sync suspended'**
  String get quotaExceededTitle;

  /// No description provided for @quotaExceededMessage.
  ///
  /// In en, this message translates to:
  /// **'Your account storage is full. Changes stay on this device and will sync once you free up space or the administrator increases the quota.'**
  String get quotaExceededMessage;

  /// No description provided for @quotaExceededSnack.
  ///
  /// In en, this message translates to:
  /// **'Sync suspended: account storage quota reached.'**
  String get quotaExceededSnack;

  /// No description provided for @storageUsageLabel.
  ///
  /// In en, this message translates to:
  /// **'Storage used'**
  String get storageUsageLabel;

  /// No description provided for @serverUrlLabel.
  ///
  /// In en, this message translates to:
  /// **'Backend Server URL'**
  String get serverUrlLabel;

  /// No description provided for @usernameLabel.
  ///
  /// In en, this message translates to:
  /// **'Username'**
  String get usernameLabel;

  /// No description provided for @passwordLabel.
  ///
  /// In en, this message translates to:
  /// **'Password'**
  String get passwordLabel;

  /// No description provided for @connectLogin.
  ///
  /// In en, this message translates to:
  /// **'Login / Connect to Server'**
  String get connectLogin;

  /// No description provided for @lanHttpWarningTitle.
  ///
  /// In en, this message translates to:
  /// **'Unencrypted connection on the local network or VPN'**
  String get lanHttpWarningTitle;

  /// No description provided for @lanHttpWarningMessage.
  ///
  /// In en, this message translates to:
  /// **'This server is reached over http:// on your local network or VPN: your password, access token, notes and attachments travel unencrypted and can be read or changed by anyone on the same network. Only continue on a network you trust.'**
  String get lanHttpWarningMessage;

  /// No description provided for @lanHttpConfirmAction.
  ///
  /// In en, this message translates to:
  /// **'Connect anyway'**
  String get lanHttpConfirmAction;

  /// No description provided for @publicHttpWarningTitle.
  ///
  /// In en, this message translates to:
  /// **'Unencrypted HTTP: this may be the public internet'**
  String get publicHttpWarningTitle;

  /// No description provided for @publicHttpWarningMessage.
  ///
  /// In en, this message translates to:
  /// **'This address is a server name or public address reached over http://, not a local-network address: it may be on the public internet. Your password, access token, notes and attachments travel in clear text and can be read, copied or changed by anyone on the path, with no guarantee of the server identity. Use https:// whenever possible.'**
  String get publicHttpWarningMessage;

  /// No description provided for @blockUnencryptedHttpTitle.
  ///
  /// In en, this message translates to:
  /// **'Block unencrypted HTTP to server names and public addresses'**
  String get blockUnencryptedHttpTitle;

  /// No description provided for @blockUnencryptedHttpOnDesc.
  ///
  /// In en, this message translates to:
  /// **'On: http:// to server names and public addresses is blocked for every address, present and future, for the Scripta server and WebDAV alike, until you turn this off. Only https://, loopback and numeric private local or VPN addresses (and local names such as nas.local, nas.home.arpa and nas.ts.net) stay allowed; unencrypted local http:// still shows warnings.'**
  String get blockUnencryptedHttpOnDesc;

  /// No description provided for @blockUnencryptedHttpOffDesc.
  ///
  /// In en, this message translates to:
  /// **'Off: http:// is also allowed to server names and public addresses on the public internet, for every address, present and future, for the Scripta server and WebDAV alike, until you turn this back on. Credentials, notes and attachments can travel in clear text. Turn this back on unless you fully accept that risk.'**
  String get blockUnencryptedHttpOffDesc;

  /// No description provided for @blockUnencryptedHttpOffWarningTitle.
  ///
  /// In en, this message translates to:
  /// **'Protection off: unencrypted HTTP to the public internet allowed'**
  String get blockUnencryptedHttpOffWarningTitle;

  /// No description provided for @blockUnencryptedHttpOffWarningMessage.
  ///
  /// In en, this message translates to:
  /// **'http:// to server names and public addresses is allowed for the Scripta server and WebDAV. Passwords, app passwords, access tokens, notes and attachments can travel in clear text over the internet and be read, copied or changed by anyone on the path, with no guarantee of the server identity. This stays off until you turn it back on.'**
  String get blockUnencryptedHttpOffWarningMessage;

  /// No description provided for @blockUnencryptedHttpDisableTitle.
  ///
  /// In en, this message translates to:
  /// **'Allow unencrypted HTTP to server names and public addresses?'**
  String get blockUnencryptedHttpDisableTitle;

  /// No description provided for @blockUnencryptedHttpDisableClearTextTitle.
  ///
  /// In en, this message translates to:
  /// **'Credentials, notes and attachments in clear text on the internet'**
  String get blockUnencryptedHttpDisableClearTextTitle;

  /// No description provided for @blockUnencryptedHttpDisableClearTextMessage.
  ///
  /// In en, this message translates to:
  /// **'Your password, app password and access token, together with your notes and attachments, travel unencrypted. Anyone on the path can read, copy and change them.'**
  String get blockUnencryptedHttpDisableClearTextMessage;

  /// No description provided for @blockUnencryptedHttpDisableImpersonationTitle.
  ///
  /// In en, this message translates to:
  /// **'No guarantee of the server identity'**
  String get blockUnencryptedHttpDisableImpersonationTitle;

  /// No description provided for @blockUnencryptedHttpDisableImpersonationMessage.
  ///
  /// In en, this message translates to:
  /// **'A fake server or a DNS redirect can impersonate your server, collect your credentials and feed Scripta altered data.'**
  String get blockUnencryptedHttpDisableImpersonationMessage;

  /// No description provided for @blockUnencryptedHttpDisableScopeTitle.
  ///
  /// In en, this message translates to:
  /// **'Both transports, every address, until you turn it back on'**
  String get blockUnencryptedHttpDisableScopeTitle;

  /// No description provided for @blockUnencryptedHttpDisableScopeMessage.
  ///
  /// In en, this message translates to:
  /// **'Scripta server and WebDAV: every http:// connection, present and future. Turning it off again will ask for this confirmation again.'**
  String get blockUnencryptedHttpDisableScopeMessage;

  /// No description provided for @blockUnencryptedHttpDisableRedirectTitle.
  ///
  /// In en, this message translates to:
  /// **'A redirect to https:// does not protect you'**
  String get blockUnencryptedHttpDisableRedirectTitle;

  /// No description provided for @blockUnencryptedHttpDisableRedirectMessage.
  ///
  /// In en, this message translates to:
  /// **'The first http:// request has already been sent in clear text, credentials included.'**
  String get blockUnencryptedHttpDisableRedirectMessage;

  /// No description provided for @blockUnencryptedHttpDisableAction.
  ///
  /// In en, this message translates to:
  /// **'Turn off and allow public HTTP'**
  String get blockUnencryptedHttpDisableAction;

  /// No description provided for @blockUnencryptedHttpDisableDetailTitle.
  ///
  /// In en, this message translates to:
  /// **'Also worth knowing'**
  String get blockUnencryptedHttpDisableDetailTitle;

  /// No description provided for @blockUnencryptedHttpDisableActionWait.
  ///
  /// In en, this message translates to:
  /// **'Turn off and allow public HTTP ({seconds}s)'**
  String blockUnencryptedHttpDisableActionWait(int seconds);

  /// No description provided for @blockUnencryptedHttpDisableWaitSemantics.
  ///
  /// In en, this message translates to:
  /// **'Turn off and allow public HTTP. Wait 5 seconds: read the warnings, then confirm.'**
  String get blockUnencryptedHttpDisableWaitSemantics;

  /// No description provided for @blockUnencryptedHttpDisableReadySemantics.
  ///
  /// In en, this message translates to:
  /// **'Wait finished: Turn off and allow public HTTP is now available.'**
  String get blockUnencryptedHttpDisableReadySemantics;

  /// No description provided for @blockUnencryptedHttpDisablePersistFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not save this change, so the protection stays on. Try again.'**
  String get blockUnencryptedHttpDisablePersistFailed;

  /// No description provided for @blockUnencryptedHttpEnablePersistFailed.
  ///
  /// In en, this message translates to:
  /// **'The protection is on for now, but this change could not be saved and may revert when the app restarts. Turn it off and on again to retry.'**
  String get blockUnencryptedHttpEnablePersistFailed;

  /// No description provided for @httpBlockedBySettingHintTitle.
  ///
  /// In en, this message translates to:
  /// **'Blocked: http:// to a server name or public address'**
  String get httpBlockedBySettingHintTitle;

  /// No description provided for @httpBlockedBySettingHintMessage.
  ///
  /// In en, this message translates to:
  /// **'The “Block unencrypted HTTP to server names and public addresses” setting is on, so this address will be refused. Use https:// or a numeric private local address, or turn that setting off in the Security section below — only if you accept credentials, notes and attachments travelling in clear text over the internet.'**
  String get httpBlockedBySettingHintMessage;

  /// No description provided for @httpAmbiguousFormTitle.
  ///
  /// In en, this message translates to:
  /// **'This address form is always rejected'**
  String get httpAmbiguousFormTitle;

  /// No description provided for @httpAmbiguousFormMessage.
  ///
  /// In en, this message translates to:
  /// **'This http:// address uses an ambiguous numeric or invalid host form (for example 3232235521 or 192.168.001.1) that different systems can read as different addresses. Scripta always rejects it, even with the security setting off. Use https://, a server name, or a canonical numeric address such as 192.168.1.1.'**
  String get httpAmbiguousFormMessage;

  /// No description provided for @connectedHttpBlockedTitle.
  ///
  /// In en, this message translates to:
  /// **'Connection blocked by the “Block unencrypted HTTP to server names and public addresses” setting'**
  String get connectedHttpBlockedTitle;

  /// No description provided for @connectedHttpBlockedMessage.
  ///
  /// In en, this message translates to:
  /// **'This connection uses http:// to a server name or public address, so sync is stopped while that setting is on. Use https://, or turn the setting off in the Security section below only if you accept credentials, notes and attachments travelling in clear text over the internet.'**
  String get connectedHttpBlockedMessage;

  /// No description provided for @syncErrorHttpBlockedBySetting.
  ///
  /// In en, this message translates to:
  /// **'Connection blocked: http:// to a server name or public address is blocked by the “Block unencrypted HTTP to server names and public addresses” setting. Use https:// or a numeric private local address, or turn that setting off in sync settings.'**
  String get syncErrorHttpBlockedBySetting;

  /// No description provided for @webdav_connect_error_httpBlockedBySetting.
  ///
  /// In en, this message translates to:
  /// **'Connection blocked: http:// to a server name or public address is blocked by the “Block unencrypted HTTP to server names and public addresses” setting. Use https:// or a numeric private local address, or turn that setting off in sync settings.'**
  String get webdav_connect_error_httpBlockedBySetting;

  /// No description provided for @disconnect.
  ///
  /// In en, this message translates to:
  /// **'Disconnect'**
  String get disconnect;

  /// No description provided for @notConnected.
  ///
  /// In en, this message translates to:
  /// **'Not connected'**
  String get notConnected;

  /// No description provided for @transportBackend.
  ///
  /// In en, this message translates to:
  /// **'Scripta Server'**
  String get transportBackend;

  /// No description provided for @transportWebDav.
  ///
  /// In en, this message translates to:
  /// **'WebDAV'**
  String get transportWebDav;

  /// No description provided for @transportBackendDesc.
  ///
  /// In en, this message translates to:
  /// **'Your dedicated Scripta server'**
  String get transportBackendDesc;

  /// No description provided for @transportWebDavDesc.
  ///
  /// In en, this message translates to:
  /// **'Nextcloud or another cloud of yours (WebDAV)'**
  String get transportWebDavDesc;

  /// No description provided for @transportBackendChip.
  ///
  /// In en, this message translates to:
  /// **'SCRIPTA SERVER'**
  String get transportBackendChip;

  /// No description provided for @transportWebDavChip.
  ///
  /// In en, this message translates to:
  /// **'WEBDAV'**
  String get transportWebDavChip;

  /// No description provided for @cloudAddressLabel.
  ///
  /// In en, this message translates to:
  /// **'Your cloud address'**
  String get cloudAddressLabel;

  /// No description provided for @cloudAddressHelper.
  ///
  /// In en, this message translates to:
  /// **'Paste your Nextcloud address: we handle the rest.'**
  String get cloudAddressHelper;

  /// No description provided for @appPasswordLabel.
  ///
  /// In en, this message translates to:
  /// **'App password'**
  String get appPasswordLabel;

  /// No description provided for @appPasswordHelpTitle.
  ///
  /// In en, this message translates to:
  /// **'How to create an app password'**
  String get appPasswordHelpTitle;

  /// No description provided for @appPasswordHelpSteps.
  ///
  /// In en, this message translates to:
  /// **'On Nextcloud: Settings → Personal → Security → Devices & sessions, then create a new app password and paste it here.\n• With two-factor authentication, your main password is rejected: an app password is required.\n• If the app password is shown in groups separated by spaces, paste it as is: spaces are removed automatically.\n• On other WebDAV clouds, create a dedicated app password or sub-account if available.'**
  String get appPasswordHelpSteps;

  /// No description provided for @webdavAdvancedOptions.
  ///
  /// In en, this message translates to:
  /// **'Advanced options'**
  String get webdavAdvancedOptions;

  /// No description provided for @webdavFolderLabel.
  ///
  /// In en, this message translates to:
  /// **'Folder name'**
  String get webdavFolderLabel;

  /// No description provided for @webdavFolderHelper.
  ///
  /// In en, this message translates to:
  /// **'Dedicated folder for Scripta notes in your cloud.'**
  String get webdavFolderHelper;

  /// No description provided for @webdavConnectAction.
  ///
  /// In en, this message translates to:
  /// **'Connect and sync'**
  String get webdavConnectAction;

  /// No description provided for @webdavCheckingPhase.
  ///
  /// In en, this message translates to:
  /// **'Connecting and checking the folder…'**
  String get webdavCheckingPhase;

  /// No description provided for @webdavSyncingPhase.
  ///
  /// In en, this message translates to:
  /// **'Syncing…'**
  String get webdavSyncingPhase;

  /// No description provided for @webdavPlainNotesNotice.
  ///
  /// In en, this message translates to:
  /// **'Notes are stored unencrypted in your cloud folder'**
  String get webdavPlainNotesNotice;

  /// No description provided for @webdavDisconnectTitle.
  ///
  /// In en, this message translates to:
  /// **'Disconnect WebDAV?'**
  String get webdavDisconnectTitle;

  /// No description provided for @webdavDisconnectMessage.
  ///
  /// In en, this message translates to:
  /// **'Your notes stay untouched on this device and in your cloud folder. Scripta only forgets the credentials for this connection.'**
  String get webdavDisconnectMessage;

  /// No description provided for @webdavDisconnectFailed.
  ///
  /// In en, this message translates to:
  /// **'Disconnect failed: the WebDAV credentials were not removed. Try again.'**
  String get webdavDisconnectFailed;

  /// No description provided for @webdavLanHttpWarningTitle.
  ///
  /// In en, this message translates to:
  /// **'Unencrypted connection on the local network or VPN'**
  String get webdavLanHttpWarningTitle;

  /// No description provided for @webdavLanHttpWarningMessage.
  ///
  /// In en, this message translates to:
  /// **'This cloud is reached over http:// on your local network or VPN: your app password, notes and attachments travel unencrypted and can be read or changed by anyone on the same network. Only continue on a network you trust, and use a dedicated app password you can revoke.'**
  String get webdavLanHttpWarningMessage;

  /// No description provided for @webdavPublicHttpWarningTitle.
  ///
  /// In en, this message translates to:
  /// **'Unencrypted HTTP: this may be the public internet'**
  String get webdavPublicHttpWarningTitle;

  /// No description provided for @webdavPublicHttpWarningMessage.
  ///
  /// In en, this message translates to:
  /// **'This address is a server name or public address reached over http://, not a local-network address: it may be on the public internet. Your app password, notes and attachments travel in clear text and can be read, copied or changed by anyone on the path, with no guarantee of the server identity. Use https:// whenever possible, and use a dedicated app password you can revoke.'**
  String get webdavPublicHttpWarningMessage;

  /// No description provided for @webdavCredentialConfirmTitle.
  ///
  /// In en, this message translates to:
  /// **'Send credentials to this host?'**
  String get webdavCredentialConfirmTitle;

  /// No description provided for @webdavCredentialConfirmMessage.
  ///
  /// In en, this message translates to:
  /// **'Your username and app password will be sent only to {host}, for the “{folder}” folder. Use a dedicated app password for Scripta, so you can revoke it at any time without changing your main password.'**
  String webdavCredentialConfirmMessage(String host, String folder);

  /// No description provided for @webdavSendCredentialsAction.
  ///
  /// In en, this message translates to:
  /// **'Send and check'**
  String get webdavSendCredentialsAction;

  /// No description provided for @webdavPreviewTitle.
  ///
  /// In en, this message translates to:
  /// **'First sync preview'**
  String get webdavPreviewTitle;

  /// No description provided for @webdavPreviewCounts.
  ///
  /// In en, this message translates to:
  /// **'Notes on this device: {local}.\nNotes already in the cloud folder: {remote}.\nThey will be merged: nothing is overwritten silently.'**
  String webdavPreviewCounts(int local, int remote);

  /// No description provided for @webdavPreviewRemoteTotals.
  ///
  /// In en, this message translates to:
  /// **'Remote library: {notes} notes ({noteBytes}), {attachments} attachments ({attachmentBytes}).'**
  String webdavPreviewRemoteTotals(
    int notes,
    String noteBytes,
    int attachments,
    String attachmentBytes,
  );

  /// No description provided for @webdavPreviewRemoteEmpty.
  ///
  /// In en, this message translates to:
  /// **'The cloud folder is empty.\nNotes to upload from this device: {local}.'**
  String webdavPreviewRemoteEmpty(int local);

  /// No description provided for @webdavPreviewUnknownFiles.
  ///
  /// In en, this message translates to:
  /// **'The folder also contains files that are not Scripta notes. A dedicated folder is recommended; those files will be left untouched.'**
  String get webdavPreviewUnknownFiles;

  /// No description provided for @webdavPreviewVaultMismatch.
  ///
  /// In en, this message translates to:
  /// **'This folder belongs to a different Scripta library. Connecting may require replacing the local library: you will be asked to confirm before anything is deleted.'**
  String get webdavPreviewVaultMismatch;

  /// No description provided for @webdavPreviewAccountSwitch.
  ///
  /// In en, this message translates to:
  /// **'This is a different account or cloud than the one used before on this device. You will be asked to confirm before any local data is deleted.'**
  String get webdavPreviewAccountSwitch;

  /// No description provided for @webdavPreviewMemoryOnly.
  ///
  /// In en, this message translates to:
  /// **'Credentials cannot be stored securely on this device: they will be kept in memory only and you will need to enter them again after restarting the app.'**
  String get webdavPreviewMemoryOnly;

  /// No description provided for @webdavConnectedSuccess.
  ///
  /// In en, this message translates to:
  /// **'WebDAV connected: synchronization completed.'**
  String get webdavConnectedSuccess;

  /// No description provided for @requiredField.
  ///
  /// In en, this message translates to:
  /// **'Required field'**
  String get requiredField;

  /// No description provided for @webdavAddressInvalid.
  ///
  /// In en, this message translates to:
  /// **'Enter a valid cloud address starting with https:// or http://.'**
  String get webdavAddressInvalid;

  /// No description provided for @webdavAddressComponentsInvalid.
  ///
  /// In en, this message translates to:
  /// **'Remove credentials, query parameters and fragments from the cloud address.'**
  String get webdavAddressComponentsInvalid;

  /// No description provided for @webdavAddressInsecure.
  ///
  /// In en, this message translates to:
  /// **'Insecure cloud address: use https:// for this address. http:// to server names and public addresses is blocked while the “Block unencrypted HTTP to server names and public addresses” setting is on, and ambiguous address forms are refused even when it is off.'**
  String get webdavAddressInsecure;

  /// No description provided for @webdavUsernameInvalid.
  ///
  /// In en, this message translates to:
  /// **'Enter a valid username, without slashes or control characters.'**
  String get webdavUsernameInvalid;

  /// No description provided for @webdavFolderInvalid.
  ///
  /// In en, this message translates to:
  /// **'Enter a single folder name, without slashes or a trailing dot.'**
  String get webdavFolderInvalid;

  /// No description provided for @webdavPreviewFolderWillBeCreated.
  ///
  /// In en, this message translates to:
  /// **'Folder to create in your cloud: “{folder}”.'**
  String webdavPreviewFolderWillBeCreated(String folder);

  /// No description provided for @webdavPreviewManifestRecovered.
  ///
  /// In en, this message translates to:
  /// **'The main Scripta manifest could not be read, so the previous valid copy will be used.'**
  String get webdavPreviewManifestRecovered;

  /// No description provided for @webdavPreviewQuota.
  ///
  /// In en, this message translates to:
  /// **'Cloud storage declared by the server — used: {used}; available: {available}.'**
  String webdavPreviewQuota(String used, String available);

  /// No description provided for @webdavPreviewQuotaUsed.
  ///
  /// In en, this message translates to:
  /// **'Cloud storage declared by the server — used: {used}.'**
  String webdavPreviewQuotaUsed(String used);

  /// No description provided for @webdavPreviewQuotaAvailable.
  ///
  /// In en, this message translates to:
  /// **'Cloud storage declared by the server — available: {available}.'**
  String webdavPreviewQuotaAvailable(String available);

  /// No description provided for @webdavConnectStillWorking.
  ///
  /// In en, this message translates to:
  /// **'Still working… This can take a while on a slow connection. Keep Scripta open; cancelling is not available while this check is running.'**
  String get webdavConnectStillWorking;

  /// No description provided for @backendDisconnectTitle.
  ///
  /// In en, this message translates to:
  /// **'Disconnect from the Scripta server?'**
  String get backendDisconnectTitle;

  /// No description provided for @backendDisconnectMessage.
  ///
  /// In en, this message translates to:
  /// **'Your notes stay on this device. Scripta will close this session and forget its credentials; you will need to sign in again to reconnect.'**
  String get backendDisconnectMessage;

  /// No description provided for @webdavQuotaExceededMessage.
  ///
  /// In en, this message translates to:
  /// **'The storage space declared by your cloud is full. Changes stay on this device and will sync once space is available again.'**
  String get webdavQuotaExceededMessage;

  /// No description provided for @webdavMemoryOnlyNotice.
  ///
  /// In en, this message translates to:
  /// **'Credentials are kept in memory only on this device: you will need to enter them again after restarting the app.'**
  String get webdavMemoryOnlyNotice;

  /// No description provided for @syncCancelledLocalDataKept.
  ///
  /// In en, this message translates to:
  /// **'Connection cancelled: local data kept.'**
  String get syncCancelledLocalDataKept;

  /// No description provided for @syncCompletedWithPending.
  ///
  /// In en, this message translates to:
  /// **'Synchronized, with some items still pending.'**
  String get syncCompletedWithPending;

  /// No description provided for @syncFullResyncKept.
  ///
  /// In en, this message translates to:
  /// **'Sync suspended: local data kept. The server reports a much smaller archive than this device.'**
  String get syncFullResyncKept;

  /// No description provided for @syncRejectedGeneric.
  ///
  /// In en, this message translates to:
  /// **'Sync failed: some items are not valid for the server.'**
  String get syncRejectedGeneric;

  /// No description provided for @syncLocalError.
  ///
  /// In en, this message translates to:
  /// **'Sync failed: local database error.'**
  String get syncLocalError;

  /// No description provided for @syncServerError.
  ///
  /// In en, this message translates to:
  /// **'Sync failed: server error.'**
  String get syncServerError;

  /// No description provided for @showPassword.
  ///
  /// In en, this message translates to:
  /// **'Show password'**
  String get showPassword;

  /// No description provided for @hidePassword.
  ///
  /// In en, this message translates to:
  /// **'Hide password'**
  String get hidePassword;

  /// No description provided for @webdav_error_invalidConfig.
  ///
  /// In en, this message translates to:
  /// **'Invalid WebDAV configuration: check address, username and folder.'**
  String get webdav_error_invalidConfig;

  /// No description provided for @webdav_error_authentication.
  ///
  /// In en, this message translates to:
  /// **'WebDAV credentials rejected: check username and app password. With two-factor authentication an app password is required.'**
  String get webdav_error_authentication;

  /// No description provided for @webdav_error_forbidden.
  ///
  /// In en, this message translates to:
  /// **'WebDAV access denied: insufficient permissions or read-only folder.'**
  String get webdav_error_forbidden;

  /// No description provided for @webdav_error_notFound.
  ///
  /// In en, this message translates to:
  /// **'WebDAV folder not found: check address and folder.'**
  String get webdav_error_notFound;

  /// No description provided for @webdav_error_notWebDav.
  ///
  /// In en, this message translates to:
  /// **'The server does not seem to offer WebDAV at this address.'**
  String get webdav_error_notWebDav;

  /// No description provided for @webdav_error_parentMissing.
  ///
  /// In en, this message translates to:
  /// **'Incomplete WebDAV path: a parent folder is missing.'**
  String get webdav_error_parentMissing;

  /// No description provided for @webdav_error_preconditionFailed.
  ///
  /// In en, this message translates to:
  /// **'Sync failed: the remote library changed during the round, try again.'**
  String get webdav_error_preconditionFailed;

  /// No description provided for @webdav_error_locked.
  ///
  /// In en, this message translates to:
  /// **'Sync failed: resource locked by the server, try again shortly.'**
  String get webdav_error_locked;

  /// No description provided for @webdav_error_tooLarge.
  ///
  /// In en, this message translates to:
  /// **'A file is too large for the WebDAV server.'**
  String get webdav_error_tooLarge;

  /// No description provided for @webdav_error_rateLimited.
  ///
  /// In en, this message translates to:
  /// **'Sync failed: request limit reached, try again shortly.'**
  String get webdav_error_rateLimited;

  /// No description provided for @webdav_error_quotaExceeded.
  ///
  /// In en, this message translates to:
  /// **'Sync suspended: storage space exhausted in the cloud folder.'**
  String get webdav_error_quotaExceeded;

  /// No description provided for @webdav_error_redirect.
  ///
  /// In en, this message translates to:
  /// **'The WebDAV address changed (redirect): reconfigure the connection with the new address.'**
  String get webdav_error_redirect;

  /// No description provided for @webdav_error_serverError.
  ///
  /// In en, this message translates to:
  /// **'Sync failed: server temporarily busy.'**
  String get webdav_error_serverError;

  /// No description provided for @webdav_error_httpError.
  ///
  /// In en, this message translates to:
  /// **'Sync failed: WebDAV server error.'**
  String get webdav_error_httpError;

  /// No description provided for @webdav_error_network.
  ///
  /// In en, this message translates to:
  /// **'Sync failed: server unreachable.'**
  String get webdav_error_network;

  /// No description provided for @webdav_error_tls.
  ///
  /// In en, this message translates to:
  /// **'Secure connection failed: server certificate invalid or unverifiable.'**
  String get webdav_error_tls;

  /// No description provided for @webdav_error_digestOnly.
  ///
  /// In en, this message translates to:
  /// **'The server only offers Digest authentication, which is not supported: Basic with an app password is required.'**
  String get webdav_error_digestOnly;

  /// No description provided for @webdav_error_localError.
  ///
  /// In en, this message translates to:
  /// **'Sync failed: local error while transferring a file.'**
  String get webdav_error_localError;

  /// No description provided for @webdav_error_timeout.
  ///
  /// In en, this message translates to:
  /// **'Sync failed: timed out while connecting to the server.'**
  String get webdav_error_timeout;

  /// No description provided for @webdav_error_invalidResponse.
  ///
  /// In en, this message translates to:
  /// **'Sync failed: invalid server response.'**
  String get webdav_error_invalidResponse;

  /// No description provided for @webdav_error_unsupportedFormat.
  ///
  /// In en, this message translates to:
  /// **'The remote library uses a newer format: update Scripta to sync it.'**
  String get webdav_error_unsupportedFormat;

  /// No description provided for @webdav_error_checksumMismatch.
  ///
  /// In en, this message translates to:
  /// **'Sync suspended: remote data corrupted or incomplete. Local data kept.'**
  String get webdav_error_checksumMismatch;

  /// No description provided for @webdav_error_validation.
  ///
  /// In en, this message translates to:
  /// **'Sync suspended: invalid remote data. Local data kept.'**
  String get webdav_error_validation;

  /// No description provided for @webdav_error_internal.
  ///
  /// In en, this message translates to:
  /// **'Sync failed: internal error.'**
  String get webdav_error_internal;

  /// No description provided for @webdav_connect_error_manifestMissingWithFiles.
  ///
  /// In en, this message translates to:
  /// **'Sync suspended: the folder contains files but the Scripta manifest is missing. Local data kept.'**
  String get webdav_connect_error_manifestMissingWithFiles;

  /// No description provided for @webdav_connect_error_manifestUnreadable.
  ///
  /// In en, this message translates to:
  /// **'Sync suspended: remote manifest unreadable. Local data kept.'**
  String get webdav_connect_error_manifestUnreadable;

  /// No description provided for @webdav_connect_error_vaultMismatch.
  ///
  /// In en, this message translates to:
  /// **'Sync suspended: the folder contains a different library than this device.'**
  String get webdav_connect_error_vaultMismatch;

  /// No description provided for @webdav_connect_error_confirmationRequired.
  ///
  /// In en, this message translates to:
  /// **'Connection cancelled: confirmation required.'**
  String get webdav_connect_error_confirmationRequired;

  /// No description provided for @webdav_connect_error_accountSwitchConfirmationRequired.
  ///
  /// In en, this message translates to:
  /// **'Sync paused: the saved account does not match the local data. Reconnect to confirm.'**
  String get webdav_connect_error_accountSwitchConfirmationRequired;

  /// No description provided for @webdav_connect_error_localNetworkPermissionDenied.
  ///
  /// In en, this message translates to:
  /// **'Local network access denied. Allow Scripta to access devices on your local network (Settings, Apps, Scripta, Permissions, Nearby devices) to reach a WebDAV server on your LAN.'**
  String get webdav_connect_error_localNetworkPermissionDenied;

  /// No description provided for @webdav_connect_error_localStateUnreadable.
  ///
  /// In en, this message translates to:
  /// **'Sync suspended to protect your data: the local sync state for this connection is unreadable or was written by a newer version of Scripta. Nothing was adopted or deleted automatically.'**
  String get webdav_connect_error_localStateUnreadable;

  /// No description provided for @webdav_connect_error_localStateInconsistent.
  ///
  /// In en, this message translates to:
  /// **'Sync suspended to protect your data: the local sync state for this connection is incomplete. Nothing was adopted or deleted automatically.'**
  String get webdav_connect_error_localStateInconsistent;

  /// No description provided for @webdav_connect_error_remoteStateRegressed.
  ///
  /// In en, this message translates to:
  /// **'Sync suspended to protect your data: the library in the cloud folder looks older than, or different from, the one this device last synced with (for example after a server restore from backup). Nothing was adopted or deleted automatically.'**
  String get webdav_connect_error_remoteStateRegressed;

  /// No description provided for @webdavStateRecoveryTitle.
  ///
  /// In en, this message translates to:
  /// **'Recover sync state'**
  String get webdavStateRecoveryTitle;

  /// No description provided for @webdavStateRecoveryMessage.
  ///
  /// In en, this message translates to:
  /// **'You can reset only this device\'s sync state for this connection and sync again as if it were the first time. Your notes and attachments are not deleted.'**
  String get webdavStateRecoveryMessage;

  /// No description provided for @webdavStateRecoveryAction.
  ///
  /// In en, this message translates to:
  /// **'Reset sync state and retry'**
  String get webdavStateRecoveryAction;

  /// No description provided for @webdavStateRecoveryConfirmTitle.
  ///
  /// In en, this message translates to:
  /// **'Reset the local sync state?'**
  String get webdavStateRecoveryConfirmTitle;

  /// No description provided for @webdavStateRecoveryConfirmMessage.
  ///
  /// In en, this message translates to:
  /// **'Only the sync state stored on this device for this connection will be reset. Notes and attachments on this device and in the cloud folder are not deleted.\n\nThe next sync will merge both sides as a first sync: conflict copies may be created, and items deleted elsewhere may reappear. If the merge would delete many items, Scripta will still ask for confirmation first.'**
  String get webdavStateRecoveryConfirmMessage;

  /// No description provided for @webdavStateRecoveryConfirmAction.
  ///
  /// In en, this message translates to:
  /// **'Reset sync state'**
  String get webdavStateRecoveryConfirmAction;

  /// No description provided for @logoutAllDevices.
  ///
  /// In en, this message translates to:
  /// **'Sign out of all devices'**
  String get logoutAllDevices;

  /// No description provided for @logoutAllDevicesConfirmTitle.
  ///
  /// In en, this message translates to:
  /// **'Sign out of all devices?'**
  String get logoutAllDevicesConfirmTitle;

  /// No description provided for @logoutAllDevicesConfirmMessage.
  ///
  /// In en, this message translates to:
  /// **'You\'ll be signed out on every device, including this one. You\'ll need to sign in again.'**
  String get logoutAllDevicesConfirmMessage;

  /// No description provided for @logoutAllDevicesConfirmAction.
  ///
  /// In en, this message translates to:
  /// **'Sign out everywhere'**
  String get logoutAllDevicesConfirmAction;

  /// No description provided for @logoutAllDevicesSuccess.
  ///
  /// In en, this message translates to:
  /// **'Signed out of all devices.'**
  String get logoutAllDevicesSuccess;

  /// No description provided for @logoutAllDevicesFailed.
  ///
  /// In en, this message translates to:
  /// **'Local session closed, but the other sessions couldn\'t be revoked.'**
  String get logoutAllDevicesFailed;

  /// No description provided for @lastSync.
  ///
  /// In en, this message translates to:
  /// **'Last sync'**
  String get lastSync;

  /// No description provided for @never.
  ///
  /// In en, this message translates to:
  /// **'Never'**
  String get never;

  /// No description provided for @online.
  ///
  /// In en, this message translates to:
  /// **'Online'**
  String get online;

  /// No description provided for @offline.
  ///
  /// In en, this message translates to:
  /// **'Offline'**
  String get offline;

  /// No description provided for @syncing.
  ///
  /// In en, this message translates to:
  /// **'Syncing...'**
  String get syncing;

  /// No description provided for @syncSuccess.
  ///
  /// In en, this message translates to:
  /// **'Synchronization completed successfully!'**
  String get syncSuccess;

  /// No description provided for @syncFailed.
  ///
  /// In en, this message translates to:
  /// **'Synchronization failed (check connection)'**
  String get syncFailed;

  /// No description provided for @loginSuccess.
  ///
  /// In en, this message translates to:
  /// **'Signed in'**
  String get loginSuccess;

  /// No description provided for @accountSwitchWipeTitle.
  ///
  /// In en, this message translates to:
  /// **'Delete local data and sign in?'**
  String get accountSwitchWipeTitle;

  /// No description provided for @accountSwitchWipeMessage.
  ///
  /// In en, this message translates to:
  /// **'Signing in with a different account or server will delete local data from this device.\nNotes to delete: {notes}.\nFolders to delete: {folders}.\nAttachments to delete: {attachments}.\nUnsynced changes that would be lost permanently: {unsynced}.\nCancel to keep everything as it is.'**
  String accountSwitchWipeMessage(
    int notes,
    int folders,
    int attachments,
    int unsynced,
  );

  /// No description provided for @accountSwitchWipeAction.
  ///
  /// In en, this message translates to:
  /// **'Delete and sign in'**
  String get accountSwitchWipeAction;

  /// No description provided for @loginCancelledLocalDataKept.
  ///
  /// In en, this message translates to:
  /// **'Sign-in cancelled: local data kept.'**
  String get loginCancelledLocalDataKept;

  /// No description provided for @fullResyncConfirmTitle.
  ///
  /// In en, this message translates to:
  /// **'Server archive much smaller than local data'**
  String get fullResyncConfirmTitle;

  /// No description provided for @fullResyncConfirmMessage.
  ///
  /// In en, this message translates to:
  /// **'The server reports a much smaller archive than this device. Sync is paused and local data is kept until you decide.\nNotes that applying it would delete from this device: {notes}.\nFolders: {folders}.\nAttachments: {attachments}.'**
  String fullResyncConfirmMessage(int notes, int folders, int attachments);

  /// No description provided for @fullResyncAcceptAction.
  ///
  /// In en, this message translates to:
  /// **'Apply and delete'**
  String get fullResyncAcceptAction;

  /// No description provided for @fullResyncKeepLocalAction.
  ///
  /// In en, this message translates to:
  /// **'Keep local data'**
  String get fullResyncKeepLocalAction;

  /// No description provided for @syncErrorConnection.
  ///
  /// In en, this message translates to:
  /// **'Unable to connect to the server'**
  String get syncErrorConnection;

  /// No description provided for @syncErrorConnectionHint.
  ///
  /// In en, this message translates to:
  /// **'Unable to connect to the server. Check your connection and try again.'**
  String get syncErrorConnectionHint;

  /// No description provided for @syncErrorLocalNetworkPermission.
  ///
  /// In en, this message translates to:
  /// **'Local network access denied. Allow Scripta to access devices on your local network (Settings, Apps, Scripta, Permissions, Nearby devices) to reach a server on your LAN.'**
  String get syncErrorLocalNetworkPermission;

  /// No description provided for @syncErrorInvalidResponse.
  ///
  /// In en, this message translates to:
  /// **'Invalid server response (malformed JSON)'**
  String get syncErrorInvalidResponse;

  /// No description provided for @syncErrorInvalidResponseShort.
  ///
  /// In en, this message translates to:
  /// **'Invalid server response'**
  String get syncErrorInvalidResponseShort;

  /// No description provided for @syncErrorUrlScheme.
  ///
  /// In en, this message translates to:
  /// **'Invalid server URL: it must start with https:// or http:// and name a server'**
  String get syncErrorUrlScheme;

  /// No description provided for @syncErrorUrlComponents.
  ///
  /// In en, this message translates to:
  /// **'Invalid server URL: do not include credentials, query or fragments'**
  String get syncErrorUrlComponents;

  /// No description provided for @syncErrorUrlInsecure.
  ///
  /// In en, this message translates to:
  /// **'Insecure URL: use https://. http:// to server names and public addresses is blocked while the “Block unencrypted HTTP to server names and public addresses” setting is on, and ambiguous address forms are refused even when it is off.'**
  String get syncErrorUrlInsecure;

  /// No description provided for @syncErrorAuthTimeout.
  ///
  /// In en, this message translates to:
  /// **'Timed out while connecting to the server'**
  String get syncErrorAuthTimeout;

  /// No description provided for @syncErrorAuth.
  ///
  /// In en, this message translates to:
  /// **'Authentication error'**
  String get syncErrorAuth;

  /// No description provided for @syncErrorInvalidCredentials.
  ///
  /// In en, this message translates to:
  /// **'Invalid credentials'**
  String get syncErrorInvalidCredentials;

  /// No description provided for @syncErrorAccountBlocked.
  ///
  /// In en, this message translates to:
  /// **'Account blocked by the administrator. Contact support.'**
  String get syncErrorAccountBlocked;

  /// No description provided for @syncErrorTooManyAttempts.
  ///
  /// In en, this message translates to:
  /// **'Too many login attempts. Wait a few minutes and try again.'**
  String get syncErrorTooManyAttempts;

  /// No description provided for @syncErrorRefreshTimeout.
  ///
  /// In en, this message translates to:
  /// **'Timed out while renewing the session'**
  String get syncErrorRefreshTimeout;

  /// No description provided for @syncErrorRefreshFailed.
  ///
  /// In en, this message translates to:
  /// **'Unable to renew the session'**
  String get syncErrorRefreshFailed;

  /// No description provided for @syncErrorSettingsDownload.
  ///
  /// In en, this message translates to:
  /// **'Unable to download remote settings'**
  String get syncErrorSettingsDownload;

  /// No description provided for @syncErrorSettingsUpdate.
  ///
  /// In en, this message translates to:
  /// **'Unable to update user settings'**
  String get syncErrorSettingsUpdate;

  /// No description provided for @syncErrorSessionExpired.
  ///
  /// In en, this message translates to:
  /// **'Session expired or unauthorized'**
  String get syncErrorSessionExpired;

  /// No description provided for @syncErrorForbidden.
  ///
  /// In en, this message translates to:
  /// **'Access denied by the server'**
  String get syncErrorForbidden;

  /// No description provided for @syncErrorRateLimited.
  ///
  /// In en, this message translates to:
  /// **'Synchronization temporarily rate-limited. Try again shortly.'**
  String get syncErrorRateLimited;

  /// No description provided for @syncErrorServerBusy.
  ///
  /// In en, this message translates to:
  /// **'Server temporarily busy, please try again shortly'**
  String get syncErrorServerBusy;

  /// No description provided for @syncErrorRejected.
  ///
  /// In en, this message translates to:
  /// **'Synchronization rejected by the server ({count} invalid items)'**
  String syncErrorRejected(int count);

  /// No description provided for @syncErrorSyncFailed.
  ///
  /// In en, this message translates to:
  /// **'Error during synchronization'**
  String get syncErrorSyncFailed;

  /// No description provided for @syncErrorOrderingReset.
  ///
  /// In en, this message translates to:
  /// **'Unable to delete positioning data'**
  String get syncErrorOrderingReset;

  /// No description provided for @fillRequiredFields.
  ///
  /// In en, this message translates to:
  /// **'Please fill in all required fields'**
  String get fillRequiredFields;

  /// No description provided for @licenseGpl.
  ///
  /// In en, this message translates to:
  /// **'GPL 3.0 License'**
  String get licenseGpl;

  /// No description provided for @openSourceTech.
  ///
  /// In en, this message translates to:
  /// **'Open Source Libraries & Technologies:'**
  String get openSourceTech;

  /// No description provided for @creditFlutter.
  ///
  /// In en, this message translates to:
  /// **'Flutter and Dart SDK, flutter_localizations, intl and path'**
  String get creditFlutter;

  /// No description provided for @creditDrift.
  ///
  /// In en, this message translates to:
  /// **'sqflite + sqflite_common_ffi local SQLite database'**
  String get creditDrift;

  /// No description provided for @creditSecureStorage.
  ///
  /// In en, this message translates to:
  /// **'flutter_secure_storage on Keystore/Keychain for JWT tokens'**
  String get creditSecureStorage;

  /// No description provided for @creditRiverpod.
  ///
  /// In en, this message translates to:
  /// **'flutter_riverpod for reactive state and dependency injection'**
  String get creditRiverpod;

  /// No description provided for @creditMarkdown.
  ///
  /// In en, this message translates to:
  /// **'flutter_md and flutter_math_fork for Markdown, GFM and math'**
  String get creditMarkdown;

  /// No description provided for @creditStorage.
  ///
  /// In en, this message translates to:
  /// **'shared_preferences and path_provider for preferences and local files'**
  String get creditStorage;

  /// No description provided for @creditFonts.
  ///
  /// In en, this message translates to:
  /// **'Inter and JetBrains Mono bundled fonts (SIL OFL)'**
  String get creditFonts;

  /// No description provided for @creditSyncArchive.
  ///
  /// In en, this message translates to:
  /// **'http, archive and file_picker for REST APIs, ZIP and files'**
  String get creditSyncArchive;

  /// No description provided for @creditUtility.
  ///
  /// In en, this message translates to:
  /// **'uuid and url_launcher for identifiers and external links'**
  String get creditUtility;

  /// No description provided for @replayTutorial.
  ///
  /// In en, this message translates to:
  /// **'Replay Initial Tutorial'**
  String get replayTutorial;

  /// No description provided for @githubRepo.
  ///
  /// In en, this message translates to:
  /// **'GitHub Repository'**
  String get githubRepo;

  /// No description provided for @searchInNote.
  ///
  /// In en, this message translates to:
  /// **'Search in note...'**
  String get searchInNote;

  /// No description provided for @previousMatch.
  ///
  /// In en, this message translates to:
  /// **'Previous match'**
  String get previousMatch;

  /// No description provided for @nextMatch.
  ///
  /// In en, this message translates to:
  /// **'Next match'**
  String get nextMatch;

  /// No description provided for @closeSearch.
  ///
  /// In en, this message translates to:
  /// **'Close search'**
  String get closeSearch;

  /// No description provided for @noMatchesFound.
  ///
  /// In en, this message translates to:
  /// **'No matches'**
  String get noMatchesFound;

  /// No description provided for @back.
  ///
  /// In en, this message translates to:
  /// **'Back'**
  String get back;

  /// No description provided for @readingEmptyTitle.
  ///
  /// In en, this message translates to:
  /// **'Nothing to read yet'**
  String get readingEmptyTitle;

  /// No description provided for @readingEmptyHint.
  ///
  /// In en, this message translates to:
  /// **'This note is empty. Switch to Edit to start writing.'**
  String get readingEmptyHint;

  /// No description provided for @readingEmptyAction.
  ///
  /// In en, this message translates to:
  /// **'Edit note'**
  String get readingEmptyAction;

  /// No description provided for @readingOutline.
  ///
  /// In en, this message translates to:
  /// **'Outline'**
  String get readingOutline;

  /// No description provided for @readingBackToTop.
  ///
  /// In en, this message translates to:
  /// **'Back to top'**
  String get readingBackToTop;

  /// No description provided for @texSyntaxError.
  ///
  /// In en, this message translates to:
  /// **'TeX syntax error'**
  String get texSyntaxError;

  /// No description provided for @copyLatex.
  ///
  /// In en, this message translates to:
  /// **'Copy LaTeX'**
  String get copyLatex;

  /// No description provided for @latexCopied.
  ///
  /// In en, this message translates to:
  /// **'LaTeX copied'**
  String get latexCopied;

  /// No description provided for @updatedOn.
  ///
  /// In en, this message translates to:
  /// **'Updated {date}'**
  String updatedOn(String date);

  /// No description provided for @noteStats.
  ///
  /// In en, this message translates to:
  /// **'{words} words · {minutes} min'**
  String noteStats(int words, int minutes);
}

class _AppLocalizationsDelegate
    extends LocalizationsDelegate<AppLocalizations> {
  const _AppLocalizationsDelegate();

  @override
  Future<AppLocalizations> load(Locale locale) {
    return SynchronousFuture<AppLocalizations>(lookupAppLocalizations(locale));
  }

  @override
  bool isSupported(Locale locale) =>
      <String>['en', 'fr', 'it'].contains(locale.languageCode);

  @override
  bool shouldReload(_AppLocalizationsDelegate old) => false;
}

AppLocalizations lookupAppLocalizations(Locale locale) {
  // Lookup logic when only language code is specified.
  switch (locale.languageCode) {
    case 'en':
      return AppLocalizationsEn();
    case 'fr':
      return AppLocalizationsFr();
    case 'it':
      return AppLocalizationsIt();
  }

  throw FlutterError(
    'AppLocalizations.delegate failed to load unsupported locale "$locale". This is likely '
    'an issue with the localizations generation tool. Please file an issue '
    'on GitHub with a reproducible sample app and the gen-l10n configuration '
    'that was used.',
  );
}
