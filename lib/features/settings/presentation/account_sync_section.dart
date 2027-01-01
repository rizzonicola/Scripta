import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../core/constants/app_constants.dart';
import '../../../core/l10n/app_localizations.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/theme/color_schemes.dart';
import '../../../core/utils/server_url.dart';
import '../../sync/models/sync_config.dart';
import '../../sync/providers/sync_provider.dart';
import '../../sync/webdav/webdav_errors.dart' show WebDavErrorKind;
import 'settings_section_header.dart';

/// Fasi leggibili del collegamento WebDAV mostrate sulla CTA.
enum _WebDavPhase { checking, syncing }

class AccountSyncSection extends ConsumerStatefulWidget {
  const AccountSyncSection({super.key});

  @override
  ConsumerState<AccountSyncSection> createState() => _AccountSyncSectionState();
}

class _AccountSyncSectionState extends ConsumerState<AccountSyncSection> {
  late final TextEditingController _serverUrlController;
  late final TextEditingController _usernameController;
  late final TextEditingController _passwordController;
  late final TextEditingController _webDavUrlController;
  late final TextEditingController _webDavUsernameController;
  late final TextEditingController _webDavPasswordController;
  late final TextEditingController _webDavFolderController;
  bool _obscurePassword = true;
  bool _obscureWebDavPassword = true;

  /// Trasporto scelto nel selettore (solo da non connessi). Parte dal
  /// trasporto dell'ultima connessione, così dopo un Disconnetti WebDAV
  /// si resta sul form WebDAV.
  late SyncTransport _selectedTransport;
  bool _webDavBusy = false;
  _WebDavPhase? _webDavPhase;
  bool _appPasswordHelpExpanded = false;
  bool _webDavAdvancedExpanded = false;
  bool _disconnectingWebDav = false;
  bool _loggingOutAll = false;
  bool _resettingOrdering = false;
  bool _acceptingFullResync = false;

  @override
  void initState() {
    super.initState();
    final syncConfig = ref.read(syncProvider);
    _serverUrlController = TextEditingController(text: syncConfig.serverUrl);
    _usernameController = TextEditingController(
      text: syncConfig.username ?? '',
    );
    _passwordController = TextEditingController();
    _selectedTransport = syncConfig.transport;
    _webDavUrlController = TextEditingController(
      text: syncConfig.isWebDav ? syncConfig.serverUrl : '',
    );
    _webDavUsernameController = TextEditingController(
      text: syncConfig.isWebDav ? (syncConfig.username ?? '') : '',
    );
    _webDavPasswordController = TextEditingController();
    _webDavFolderController = TextEditingController(
      text: syncConfig.webdavFolder ?? 'Scripta',
    );
  }

  @override
  void dispose() {
    _serverUrlController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    _webDavUrlController.dispose();
    _webDavUsernameController.dispose();
    _webDavPasswordController.dispose();
    _webDavFolderController.dispose();
    super.dispose();
  }

  String _formatTimestamp(DateTime? dateTime, String neverText) {
    if (dateTime == null) return neverText;
    return DateFormat('dd/MM/yyyy HH:mm').format(dateTime);
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var value = bytes.toDouble();
    var unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    return unit == 0
        ? '$bytes B'
        : '${value.toStringAsFixed(1)} ${units[unit]}';
  }

  /// Conferma un'azione distruttiva. Restituisce true solo se l'utente
  /// conferma e il widget è ancora montato.
  Future<bool> _confirmDestructiveAction(
    BuildContext context,
    AppLocalizations l10n, {
    required String title,
    required String message,
    required String action,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.cancel),
          ),
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(dialogContext).dangerColor,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(action),
          ),
        ],
      ),
    );
    return confirmed == true && mounted && context.mounted;
  }

  Future<void> _confirmResetOrdering(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    final confirmed = await _confirmDestructiveAction(
      context,
      l10n,
      title: l10n.deleteOrderingDataConfirmTitle,
      message: l10n.deleteOrderingDataConfirmMessage,
      action: l10n.deleteOrderingDataAction,
    );
    if (!confirmed) return;

    setState(() => _resettingOrdering = true);
    final ok = await ref.read(syncProvider.notifier).resetOrdering();
    if (!mounted || !context.mounted) return;
    setState(() => _resettingOrdering = false);

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(ok ? l10n.orderingDataDeleted : l10n.orderingResetFailed),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _confirmLogoutAll(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    final confirmed = await _confirmDestructiveAction(
      context,
      l10n,
      title: l10n.logoutAllDevicesConfirmTitle,
      message: l10n.logoutAllDevicesConfirmMessage,
      action: l10n.logoutAllDevicesConfirmAction,
    );
    if (!confirmed) return;

    setState(() => _loggingOutAll = true);
    final revoked = await ref.read(syncProvider.notifier).logoutAllDevices();
    if (!mounted || !context.mounted) return;
    setState(() => _loggingOutAll = false);

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          revoked ? l10n.logoutAllDevicesSuccess : l10n.logoutAllDevicesFailed,
        ),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  /// DATA-01/UX-01: conferma esplicita, con conteggi, prima che un login
  /// con un'altra identità cancelli la libreria locale. Annullare lascia
  /// dati e sessione precedente intatti (il provider non tocca nulla).
  Future<bool> _confirmAccountSwitchWipe(
    AppLocalizations l10n,
    AccountSwitchWipeInfo info,
  ) async {
    if (!mounted) return false;
    final confirmed = await _confirmDestructiveAction(
      context,
      l10n,
      title: l10n.accountSwitchWipeTitle,
      message: l10n.accountSwitchWipeMessage(
        info.notes,
        info.folders,
        info.attachments,
        info.unsynced,
      ),
      action: l10n.accountSwitchWipeAction,
    );
    return confirmed && mounted;
  }

  /// DATA-04/SEC-06: riquadro di conferma per un `full_resync` bloccato.
  /// Finché l'utente non accetta, la sync resta sospesa e i dati locali
  /// sono conservati; «conserva» chiude il riquadro senza accettare nulla.
  Widget _buildFullResyncConfirmation(
    BuildContext context,
    ThemeData theme,
    AppLocalizations l10n,
    FullResyncConfirmation pending,
  ) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.warningColor.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(AppTheme.radiusSmall),
        border: Border.all(color: theme.warningColor.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.warning_amber_rounded,
                size: 16,
                color: theme.warningColor,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  l10n.fullResyncConfirmTitle,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.warningColor,
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            l10n.fullResyncConfirmMessage(
              pending.notesToDelete,
              pending.foldersToDelete,
              pending.attachmentsToDelete,
            ),
            style: theme.textTheme.bodySmall?.copyWith(fontSize: 12),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            children: [
              TextButton(
                onPressed: _acceptingFullResync
                    ? null
                    : () => ref
                          .read(syncProvider.notifier)
                          .dismissPendingFullResync(),
                child: Text(l10n.fullResyncKeepLocalAction),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: theme.dangerColor,
                ),
                onPressed: _acceptingFullResync
                    ? null
                    : () async {
                        setState(() => _acceptingFullResync = true);
                        final ok = await ref
                            .read(syncProvider.notifier)
                            .acceptPendingFullResync();
                        if (!mounted || !context.mounted) return;
                        setState(() => _acceptingFullResync = false);
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              ok ? l10n.syncSuccess : l10n.syncFailed,
                            ),
                            behavior: SnackBarBehavior.floating,
                          ),
                        );
                      },
                child: Text(l10n.fullResyncAcceptAction),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Avviso persistente per un server http in rete privata locale
  /// (issue #11): password, token e note viaggiano non cifrati sulla
  /// LAN. Stesso riquadro degli altri avvisi della sezione (quota,
  /// full resync); mai mostrato per https o loopback.
  Widget _buildLanHttpWarning(
    ThemeData theme,
    AppLocalizations l10n, {
    bool webDav = false,
  }) {
    // liveRegion: quando l'avviso compare (digitazione o connessione già
    // configurata) lo screen reader lo annuncia senza doverlo cercare.
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: theme.warningColor.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(AppTheme.radiusSmall),
          border: Border.all(color: theme.warningColor.withValues(alpha: 0.45)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.warning_amber_rounded,
                  size: 16,
                  color: theme.warningColor,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    webDav
                        ? l10n.webdavLanHttpWarningTitle
                        : l10n.lanHttpWarningTitle,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.warningColor,
                      fontSize: 12,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              webDav
                  ? l10n.webdavLanHttpWarningMessage
                  : l10n.lanHttpWarningMessage,
              style: theme.textTheme.bodySmall?.copyWith(fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  /// Conferma esplicita prima di inviare credenziali a un server http
  /// in rete locale: stesso pattern dei dialog di conferma esistenti,
  /// ma l'azione non è distruttiva e non usa il colore di pericolo.
  Future<bool> _confirmLanHttpConnection(AppLocalizations l10n) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        icon: Icon(
          Icons.warning_amber_rounded,
          color: Theme.of(dialogContext).warningColor,
        ),
        title: Text(l10n.lanHttpWarningTitle),
        content: Text(l10n.lanHttpWarningMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.lanHttpConfirmAction),
          ),
        ],
      ),
    );
    return confirmed == true && mounted;
  }

  @override
  Widget build(BuildContext context) {
    final syncConfig = ref.watch(syncProvider);
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);

    if (_serverUrlController.text.isEmpty && syncConfig.serverUrl.isNotEmpty) {
      _serverUrlController.text = syncConfig.serverUrl;
    }

    return AutofillGroup(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SettingsSectionHeader(l10n.accountServerSection),
          _buildAccountCard(context, theme, syncConfig, l10n),

          const SizedBox(height: 24),

          SettingsSectionHeader(l10n.syncTogglesSection),
          _buildSyncTogglesCard(context, theme, syncConfig, l10n),
        ],
      ),
    );
  }

  Widget _buildAccountCard(
    BuildContext context,
    ThemeData theme,
    SyncConfig syncConfig,
    AppLocalizations l10n,
  ) {
    // La severità arriva dallo stato, non dal testo: un errore non deve
    // essere mostrato con l'icona verde del successo.
    final messageKind = syncConfig.lastSyncMessageKind ?? SyncMessageKind.info;
    final messageColor = switch (messageKind) {
      SyncMessageKind.error => theme.dangerColor,
      SyncMessageKind.warning => theme.warningColor,
      SyncMessageKind.success ||
      SyncMessageKind.info => theme.colorScheme.primary,
    };
    final messageIcon = switch (messageKind) {
      SyncMessageKind.error => Icons.error_outline_rounded,
      SyncMessageKind.warning => Icons.warning_amber_rounded,
      SyncMessageKind.success => Icons.check_circle_outline_rounded,
      SyncMessageKind.info => Icons.sync_rounded,
    };
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _buildStatusBadge(theme, syncConfig, l10n),
                const Spacer(),
                if (syncConfig.lastSyncTime != null) ...[
                  Icon(
                    Icons.history_rounded,
                    size: 15,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '${l10n.lastSync}: ${_formatTimestamp(syncConfig.lastSyncTime, l10n.never)}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.mutedTextColor,
                      fontSize: 12,
                    ),
                  ),
                ],
              ],
            ),

            if (syncConfig.lastSyncMessage != null) ...[
              const SizedBox(height: 10),
              // Successo e informazioni sono già detti dal badge e da
              // "Ultimo sync": restano una riga sobria. Solo errori e avvisi
              // meritano il riquadro tinto che chiede attenzione.
              if (messageKind == SyncMessageKind.success ||
                  messageKind == SyncMessageKind.info)
                Row(
                  children: [
                    Icon(
                      messageIcon,
                      size: 15,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        syncConfig.lastSyncMessage!,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.mutedTextColor,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ],
                )
              else
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: messageColor.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(AppTheme.radiusSmall),
                  ),
                  child: Row(
                    children: [
                      Icon(messageIcon, size: 14, color: messageColor),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          syncConfig.lastSyncMessage!,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: messageColor,
                            fontSize: 12,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],

            if (syncConfig.lastError != null) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: theme.dangerColor.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(AppTheme.radiusSmall),
                  border: Border.all(
                    color: theme.dangerColor.withValues(alpha: 0.35),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.error_outline_rounded,
                      size: 14,
                      color: theme.dangerColor,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        syncConfig.lastError!,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.dangerColor,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],

            if (syncConfig.quotaExceeded && syncConfig.quotaKnown) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: theme.warningColor.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(AppTheme.radiusSmall),
                  border: Border.all(
                    color: theme.warningColor.withValues(alpha: 0.45),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.pause_circle_outline_rounded,
                          size: 16,
                          color: theme.warningColor,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            l10n.quotaExceededTitle,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.warningColor,
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      l10n.quotaExceededMessage,
                      style: theme.textTheme.bodySmall?.copyWith(fontSize: 12),
                    ),
                    if (syncConfig.storageQuotaBytes > 0) ...[
                      const SizedBox(height: 6),
                      Text(
                        '${l10n.storageUsageLabel}: ${_formatBytes(syncConfig.storageUsageBytes)} / ${_formatBytes(syncConfig.storageQuotaBytes)}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],

            if (ref.read(syncProvider.notifier).pendingFullResync
                case final pending?) ...[
              const SizedBox(height: 10),
              _buildFullResyncConfirmation(context, theme, l10n, pending),
            ],

            const SizedBox(height: 16),
            const Divider(height: 1),
            const SizedBox(height: 16),

            if (syncConfig.isAuthenticated) ...[
              // Riga identità: stessa anatomia per i due trasporti,
              // cambiano avatar, riga secondaria e chip.
              Row(
                children: [
                  CircleAvatar(
                    backgroundColor: theme.colorScheme.primary.withValues(
                      alpha: 0.14,
                    ),
                    radius: 22,
                    child: syncConfig.isWebDav
                        ? Icon(
                            Icons.folder_outlined,
                            size: 20,
                            color: theme.colorScheme.primary,
                          )
                        : Text(
                            (syncConfig.username?.isNotEmpty == true
                                    ? syncConfig.username![0]
                                    : 'U')
                                .toUpperCase(),
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w600,
                              color: theme.colorScheme.primary,
                            ),
                          ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                syncConfig.username ?? l10n.usernameLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleMedium,
                              ),
                            ),
                            const SizedBox(width: 8),
                            _buildTransportChip(
                              theme,
                              syncConfig.isWebDav
                                  ? l10n.transportWebDavChip
                                  : l10n.transportBackendChip,
                            ),
                            if (syncConfig.isWebDav) ...[
                              const SizedBox(width: 6),
                              _buildTransportChip(
                                theme,
                                l10n.betaChip,
                                beta: true,
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 1),
                        Text(
                          syncConfig.isWebDav
                              ? '${syncConfig.webdavHost ?? ''} · '
                                    '${syncConfig.webdavFolder ?? 'Scripta'}'
                              : syncConfig.serverUrl,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.mutedTextColor,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (syncConfig.isWebDav) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    Icon(
                      Icons.info_outline_rounded,
                      size: 15,
                      color: theme.mutedTextColor,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        l10n.webdavPlainNotesNotice,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.mutedTextColor,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
              // Avviso persistente anche a connessione già configurata:
              // finché il trasporto è http in LAN, il rischio resta.
              if (isLanHttpServerUrl(syncConfig.serverUrl)) ...[
                const SizedBox(height: 12),
                _buildLanHttpWarning(theme, l10n, webDav: syncConfig.isWebDav),
              ],
              const SizedBox(height: 12),
              const Divider(height: 1),
              const SizedBox(height: 2),
              if (syncConfig.isWebDav)
                // Niente "esci da tutti i dispositivi": sul WebDAV non
                // esiste una sessione da revocare. Solo Disconnetti, con
                // dialog che dichiara la semantica.
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: _disconnectingWebDav
                        ? null
                        : () => _confirmDisconnectWebDav(l10n),
                    style: TextButton.styleFrom(
                      foregroundColor: theme.dangerColor,
                      minimumSize: const Size(0, 48),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      textStyle: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    child: Text(l10n.disconnect),
                  ),
                )
              else
                Row(
                  children: [
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton(
                          onPressed: _loggingOutAll
                              ? null
                              : () => _confirmLogoutAll(context, l10n),
                          style: TextButton.styleFrom(
                            foregroundColor: theme.dangerColor.withValues(
                              alpha: 0.8,
                            ),
                            disabledForegroundColor: theme.dangerColor
                                .withValues(alpha: 0.4),
                            minimumSize: const Size(0, 48),
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            textStyle: theme.textTheme.bodySmall?.copyWith(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                          child: Text(
                            l10n.logoutAllDevices,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: () {
                        ref.read(syncProvider.notifier).logout();
                      },
                      style: TextButton.styleFrom(
                        foregroundColor: theme.dangerColor,
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        textStyle: theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      child: Text(l10n.disconnect),
                    ),
                  ],
                ),
            ] else ...[
              _buildTransportSelector(context, theme, l10n),
              const SizedBox(height: 8),
              Semantics(
                liveRegion: true,
                child: Text(
                  _selectedTransport == SyncTransport.webdav
                      ? l10n.transportWebDavDesc
                      : l10n.transportBackendDesc,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.mutedTextColor,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              AnimatedSwitcher(
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 200),
                child: KeyedSubtree(
                  key: ValueKey(_selectedTransport),
                  child: _selectedTransport == SyncTransport.webdav
                      ? _buildWebDavForm(context, theme, syncConfig, l10n)
                      : _buildBackendForm(context, theme, syncConfig, l10n),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// Chip sobria del trasporto attivo (e BETA per WebDAV): sostituisce
  /// il selettore da connessi. Colori solo da tema.
  Widget _buildTransportChip(
    ThemeData theme,
    String label, {
    bool beta = false,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: beta
            ? theme.colorScheme.secondaryContainer
            : theme.colorScheme.primaryContainer,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: beta
              ? theme.colorScheme.onSecondaryContainer
              : theme.colorScheme.onPrimaryContainer,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.6,
        ),
      ),
    );
  }

  /// Selettore di trasporto a due segmenti, solo da non connessi:
  /// 48dp, icona + etichetta + spunta sul segmento attivo (lo stato non
  /// è mai solo colore).
  Widget _buildTransportSelector(
    BuildContext context,
    ThemeData theme,
    AppLocalizations l10n,
  ) {
    return SizedBox(
      width: double.infinity,
      child: SegmentedButton<SyncTransport>(
        segments: [
          ButtonSegment(
            value: SyncTransport.backend,
            icon: const Icon(Icons.dns_outlined, size: 18),
            label: Text(l10n.transportBackend),
          ),
          ButtonSegment(
            value: SyncTransport.webdav,
            icon: const Icon(Icons.cloud_outlined, size: 18),
            label: Text(l10n.transportWebDav),
          ),
        ],
        selected: {_selectedTransport},
        showSelectedIcon: true,
        style: SegmentedButton.styleFrom(
          minimumSize: const Size(0, 48),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        onSelectionChanged: _webDavBusy
            ? null
            : (selection) {
                setState(() => _selectedTransport = selection.first);
              },
      ),
    );
  }

  /// Riga espandibile (aiuto password app, opzioni avanzate): target
  /// 48dp, stato espanso annunciato, nessun componente nuovo.
  Widget _buildExpandableSection(
    ThemeData theme, {
    required String title,
    required bool expanded,
    required ValueChanged<bool> onChanged,
    required Widget child,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          button: true,
          expanded: expanded,
          label: title,
          onTap: () => onChanged(!expanded),
          child: InkWell(
            onTap: () => onChanged(!expanded),
            borderRadius: BorderRadius.circular(AppTheme.radiusSmall),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Icon(
                    expanded
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 20,
                    color: theme.colorScheme.primary,
                  ),
                ],
              ),
            ),
          ),
        ),
        if (expanded) child,
      ],
    );
  }

  /// Form WebDAV geometricamente identico a quello backend: stessi tre
  /// campi filled, stesse icone di posizione, stessa CTA piena.
  /// Cambiano etichette, icona del primo campo, helper e testo CTA.
  /// Niente chip preset provider: il provider si rileva da URL/risposta.
  Widget _buildWebDavForm(
    BuildContext context,
    ThemeData theme,
    SyncConfig syncConfig,
    AppLocalizations l10n,
  ) {
    final busy = _webDavBusy || syncConfig.isSyncing;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: _webDavUrlController,
          enabled: !busy,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.next,
          autofillHints: const [AutofillHints.url],
          decoration: InputDecoration(
            labelText: l10n.cloudAddressLabel,
            hintText: 'https://cloud.example.com',
            helperText: l10n.cloudAddressHelper,
            prefixIcon: const Icon(Icons.cloud_outlined, size: 20),
          ),
        ),
        // Avviso LAN dedicato, in tempo reale mentre si digita.
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: _webDavUrlController,
          builder: (context, value, child) {
            if (!isLanHttpServerUrl(value.text)) {
              return const SizedBox.shrink();
            }
            return Padding(
              padding: const EdgeInsets.only(top: 12),
              child: _buildLanHttpWarning(theme, l10n, webDav: true),
            );
          },
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _webDavUsernameController,
          enabled: !busy,
          textInputAction: TextInputAction.next,
          textCapitalization: TextCapitalization.none,
          autofillHints: const [AutofillHints.username],
          autocorrect: false,
          enableSuggestions: false,
          decoration: InputDecoration(
            labelText: l10n.usernameLabel,
            hintText: 'mario.rossi',
            prefixIcon: const Icon(Icons.person_outline_rounded, size: 20),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _webDavPasswordController,
          enabled: !busy,
          obscureText: _obscureWebDavPassword,
          textInputAction: TextInputAction.done,
          autofillHints: const [AutofillHints.password],
          decoration: InputDecoration(
            labelText: l10n.appPasswordLabel,
            prefixIcon: const Icon(Icons.lock_outline_rounded, size: 20),
            suffixIcon: IconButton(
              tooltip: _obscureWebDavPassword
                  ? l10n.showPassword
                  : l10n.hidePassword,
              icon: Icon(
                _obscureWebDavPassword
                    ? Icons.visibility_outlined
                    : Icons.visibility_off_outlined,
                size: 20,
              ),
              onPressed: busy
                  ? null
                  : () {
                      setState(() {
                        _obscureWebDavPassword = !_obscureWebDavPassword;
                      });
                    },
            ),
          ),
        ),
        _buildExpandableSection(
          theme,
          title: l10n.appPasswordHelpTitle,
          expanded: _appPasswordHelpExpanded,
          onChanged: (value) =>
              setState(() => _appPasswordHelpExpanded = value),
          child: Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              l10n.appPasswordHelpSteps,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.mutedTextColor,
              ),
            ),
          ),
        ),
        _buildExpandableSection(
          theme,
          title: l10n.webdavAdvancedOptions,
          expanded: _webDavAdvancedExpanded,
          onChanged: (value) => setState(() => _webDavAdvancedExpanded = value),
          child: Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: TextField(
              controller: _webDavFolderController,
              enabled: !busy,
              textInputAction: TextInputAction.done,
              textCapitalization: TextCapitalization.none,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(
                labelText: l10n.webdavFolderLabel,
                hintText: 'Scripta',
                helperText: l10n.webdavFolderHelper,
                prefixIcon: const Icon(Icons.folder_outlined, size: 20),
              ),
            ),
          ),
        ),
        const SizedBox(height: 4),
        SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
            icon: busy
                ? SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: theme.colorScheme.onPrimary,
                    ),
                  )
                : const Icon(Icons.cloud_sync_outlined, size: 18),
            label: Semantics(
              liveRegion: true,
              child: Text(switch (_webDavPhase) {
                _WebDavPhase.checking => l10n.webdavCheckingPhase,
                _WebDavPhase.syncing => l10n.webdavSyncingPhase,
                null => l10n.webdavConnectAction,
              }),
            ),
            onPressed: busy ? null : () => _connectWebDav(context, l10n),
          ),
        ),
      ],
    );
  }

  /// Testo errore WebDAV nella lingua dell'interfaccia: il provider
  /// espone il kind tipizzato, la UI lo mappa sulle chiavi l10n.
  String _webDavErrorText(AppLocalizations l10n) {
    final kind = ref.read(syncProvider.notifier).lastWebDavErrorKind;
    if (kind == null) {
      return ref.read(syncProvider).lastError ?? l10n.syncFailed;
    }
    return switch (kind) {
      WebDavErrorKind.invalidConfig => l10n.webdav_error_invalidConfig,
      WebDavErrorKind.authentication => l10n.webdav_error_authentication,
      WebDavErrorKind.forbidden => l10n.webdav_error_forbidden,
      WebDavErrorKind.notFound => l10n.webdav_error_notFound,
      WebDavErrorKind.notWebDav => l10n.webdav_error_notWebDav,
      WebDavErrorKind.parentMissing => l10n.webdav_error_parentMissing,
      WebDavErrorKind.preconditionFailed =>
        l10n.webdav_error_preconditionFailed,
      WebDavErrorKind.locked => l10n.webdav_error_locked,
      WebDavErrorKind.tooLarge => l10n.webdav_error_tooLarge,
      WebDavErrorKind.rateLimited => l10n.webdav_error_rateLimited,
      WebDavErrorKind.quotaExceeded => l10n.webdav_error_quotaExceeded,
      WebDavErrorKind.redirect => l10n.webdav_error_redirect,
      WebDavErrorKind.serverError => l10n.webdav_error_serverError,
      WebDavErrorKind.httpError => l10n.webdav_error_httpError,
      WebDavErrorKind.network => l10n.webdav_error_network,
      WebDavErrorKind.tls => l10n.webdav_error_tls,
      WebDavErrorKind.digestOnly => l10n.webdav_error_digestOnly,
      WebDavErrorKind.localError => l10n.webdav_error_localError,
      WebDavErrorKind.timeout => l10n.webdav_error_timeout,
      WebDavErrorKind.invalidResponse => l10n.webdav_error_invalidResponse,
      WebDavErrorKind.unsupportedFormat => l10n.webdav_error_unsupportedFormat,
      WebDavErrorKind.checksumMismatch => l10n.webdav_error_checksumMismatch,
      WebDavErrorKind.validation => l10n.webdav_error_validation,
    };
  }

  String _webDavHostForDisplay(String url) {
    final withScheme = url.contains('://') ? url : 'https://$url';
    final host = Uri.tryParse(withScheme)?.host ?? '';
    return host.isEmpty ? url : host;
  }

  /// Conferma prima che le credenziali lascino il dispositivo: host di
  /// destinazione, cartella e scope della password app. Con avviso LAN
  /// dedicato se l'host è http in rete locale.
  Future<bool> _confirmWebDavCredentials(
    AppLocalizations l10n, {
    required String host,
    required String folder,
    required bool lanHttp,
  }) async {
    final theme = Theme.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        icon: lanHttp
            ? Icon(
                Icons.warning_amber_rounded,
                color: Theme.of(dialogContext).warningColor,
              )
            : const Icon(Icons.cloud_outlined),
        title: Text(l10n.webdavCredentialConfirmTitle),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.webdavCredentialConfirmMessage(host, folder)),
              if (lanHttp) ...[
                const SizedBox(height: 12),
                _buildLanHttpWarning(theme, l10n, webDav: true),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.webdavSendCredentialsAction),
          ),
        ],
      ),
    );
    return confirmed == true && mounted;
  }

  /// Anteprima primo sync con conteggi: conferma obbligatoria prima di
  /// toccare i dati. Include avvisi LAN, file estranei, libreria
  /// diversa, cambio account e credenziali solo in memoria.
  Future<bool> _confirmWebDavPreview(
    AppLocalizations l10n,
    WebDavConnectPreview preview,
  ) async {
    final theme = Theme.of(context);
    Widget warningLine(String text) => Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            Icons.warning_amber_rounded,
            size: 15,
            color: theme.warningColor,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              text,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.warningColor,
              ),
            ),
          ),
        ],
      ),
    );
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.webdavPreviewTitle),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${preview.host} · ${preview.folder}',
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                preview.remoteEmpty
                    ? l10n.webdavPreviewRemoteEmpty(preview.localNoteCount)
                    : l10n.webdavPreviewCounts(
                        preview.localNoteCount,
                        preview.remoteNoteCount,
                      ),
              ),
              if (preview.manifestMissingWithFiles)
                warningLine(l10n.webdav_connect_error_manifestMissingWithFiles)
              else if (preview.remoteHasUnknownFiles)
                warningLine(l10n.webdavPreviewUnknownFiles),
              if (preview.vaultMismatch)
                warningLine(l10n.webdavPreviewVaultMismatch),
              if (preview.requiresAccountSwitchWipe)
                warningLine(l10n.webdavPreviewAccountSwitch),
              if (preview.memoryOnlyCredentials)
                warningLine(l10n.webdavPreviewMemoryOnly),
              if (preview.isLanHttp) ...[
                const SizedBox(height: 12),
                _buildLanHttpWarning(theme, l10n, webDav: true),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.webdavConnectAction),
          ),
        ],
      ),
    );
    return confirmed == true && mounted;
  }

  /// Flusso unico "Collega e sincronizza": conferma host/scope prima
  /// dell'invio credenziali → anteprima con conteggi → collegamento.
  /// In caso di errore i campi restano compilati.
  Future<void> _connectWebDav(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    final url = _webDavUrlController.text.trim();
    final username = _webDavUsernameController.text.trim();
    final password = _webDavPasswordController.text;
    final folder = _webDavFolderController.text.trim().isEmpty
        ? 'Scripta'
        : _webDavFolderController.text.trim();

    if (url.isEmpty || username.isEmpty || password.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.fillRequiredFields),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    final confirmedSend = await _confirmWebDavCredentials(
      l10n,
      host: _webDavHostForDisplay(url),
      folder: folder,
      lanHttp: isLanHttpServerUrl(url),
    );
    if (!confirmedSend || !context.mounted) return;

    setState(() {
      _webDavBusy = true;
      _webDavPhase = _WebDavPhase.checking;
    });
    var cancelledByUser = false;
    // Un solo flusso provider: risoluzione e anteprima interne, il
    // dialog con i conteggi è la callback confirmPreview; la fase
    // passa a "sincronizzazione" solo dopo la conferma.
    final success = await ref
        .read(syncProvider.notifier)
        .connectWebDav(
          url: url,
          username: username,
          password: password,
          folder: folder,
          confirmPreview: (preview) async {
            final confirmed = await _confirmWebDavPreview(l10n, preview);
            cancelledByUser = !confirmed;
            if (confirmed && mounted) {
              setState(() => _webDavPhase = _WebDavPhase.syncing);
            }
            return confirmed;
          },
          confirmAccountSwitch: (info) async {
            final confirmed = await _confirmAccountSwitchWipe(l10n, info);
            cancelledByUser = !confirmed;
            return confirmed;
          },
        );
    if (!mounted || !context.mounted) return;
    setState(() {
      _webDavBusy = false;
      _webDavPhase = null;
    });

    if (success) {
      TextInput.finishAutofillContext();
      _webDavPasswordController.clear();
      final config = ref.read(syncProvider);
      final syncOk = config.lastSyncMessageKind == SyncMessageKind.success;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            syncOk
                ? l10n.webdavConnectedSuccess
                : '${l10n.loginSuccess}: '
                      '${config.lastSyncMessage ?? l10n.syncFailed}',
          ),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } else if (!cancelledByUser) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(_webDavErrorText(l10n)),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  /// Disconnetti WebDAV: dialog che dichiara la semantica (note intatte
  /// ovunque, si dimenticano solo le credenziali), poi si resta sul
  /// form WebDAV da non connessi.
  Future<void> _confirmDisconnectWebDav(AppLocalizations l10n) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.webdavDisconnectTitle),
        content: Text(l10n.webdavDisconnectMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.disconnect),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _disconnectingWebDav = true);
    await ref.read(syncProvider.notifier).disconnectWebDav();
    if (!mounted) return;
    setState(() {
      _disconnectingWebDav = false;
      _selectedTransport = SyncTransport.webdav;
    });
  }

  /// Form backend storico, invariato: cambia solo il selettore sopra.
  Widget _buildBackendForm(
    BuildContext context,
    ThemeData theme,
    SyncConfig syncConfig,
    AppLocalizations l10n,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: _serverUrlController,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.next,
          autofillHints: const [AutofillHints.url],
          decoration: InputDecoration(
            labelText: l10n.serverUrlLabel,
            hintText: AppConstants.serverUrlPlaceholder,
            prefixIcon: const Icon(Icons.dns_outlined, size: 20),
          ),
        ),
        // Avviso in tempo reale mentre si digita l'URL: compare
        // solo per http in rete privata locale, mai per https o
        // loopback.
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: _serverUrlController,
          builder: (context, value, child) {
            if (!isLanHttpServerUrl(value.text)) {
              return const SizedBox.shrink();
            }
            return Padding(
              padding: const EdgeInsets.only(top: 12),
              child: _buildLanHttpWarning(theme, l10n),
            );
          },
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _usernameController,
          textInputAction: TextInputAction.next,
          textCapitalization: TextCapitalization.none,
          autofillHints: const [AutofillHints.username],
          autocorrect: false,
          enableSuggestions: false,
          decoration: InputDecoration(
            labelText: l10n.usernameLabel,
            hintText: 'mario.rossi',
            prefixIcon: const Icon(Icons.person_outline_rounded, size: 20),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _passwordController,
          obscureText: _obscurePassword,
          textInputAction: TextInputAction.done,
          autofillHints: const [AutofillHints.password],
          decoration: InputDecoration(
            labelText: l10n.passwordLabel,
            prefixIcon: const Icon(Icons.lock_outline_rounded, size: 20),
            suffixIcon: IconButton(
              tooltip: _obscurePassword ? l10n.showPassword : l10n.hidePassword,
              icon: Icon(
                _obscurePassword
                    ? Icons.visibility_outlined
                    : Icons.visibility_off_outlined,
                size: 20,
              ),
              onPressed: () {
                setState(() {
                  _obscurePassword = !_obscurePassword;
                });
              },
            ),
          ),
        ),
        const SizedBox(height: 16),
        SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(0, 48)),
            icon: syncConfig.isSyncing
                ? SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: theme.colorScheme.onPrimary,
                    ),
                  )
                : const Icon(Icons.login_rounded, size: 18),
            label: Text(
              syncConfig.isSyncing ? l10n.syncing : l10n.connectLogin,
            ),
            onPressed: syncConfig.isSyncing
                ? null
                : () async {
                    final serverUrl = _serverUrlController.text.trim();
                    final username = _usernameController.text.trim();
                    final password = _passwordController.text;

                    if (serverUrl.isEmpty ||
                        username.isEmpty ||
                        password.isEmpty) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(l10n.fillRequiredFields),
                          behavior: SnackBarBehavior.floating,
                        ),
                      );
                      return;
                    }

                    // http in rete locale: conferma esplicita
                    // prima di inviare le credenziali in chiaro.
                    // Solo se l'URL è altrimenti valido, così un
                    // URL sbagliato mostra subito il suo errore.
                    var lanHttp = false;
                    try {
                      lanHttp = isLanHttpServerUrl(cleanServerUrl(serverUrl));
                    } on ServerUrlException {
                      lanHttp = false;
                    }
                    if (lanHttp && !await _confirmLanHttpConnection(l10n)) {
                      return;
                    }
                    if (!context.mounted) return;

                    var cancelledByUser = false;
                    final success = await ref
                        .read(syncProvider.notifier)
                        .login(
                          serverUrl: serverUrl,
                          username: username,
                          password: password,
                          // DATA-01: senza conferma esplicita il
                          // provider annulla il login e conserva
                          // dati e sessione precedente.
                          confirmAccountSwitch: (info) async {
                            final confirmed = await _confirmAccountSwitchWipe(
                              l10n,
                              info,
                            );
                            cancelledByUser = !confirmed;
                            return confirmed;
                          },
                        );

                    if (!context.mounted) return;
                    if (success) {
                      TextInput.finishAutofillContext();
                      _passwordController.clear();
                      // UX-05: «sincronizzazione completata» solo se
                      // la sync iniziale è davvero riuscita; se è
                      // fallita o sospesa, accesso riuscito + motivo.
                      final config = ref.read(syncProvider);
                      final syncOk =
                          config.lastSyncMessageKind == SyncMessageKind.success;
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            syncOk
                                ? l10n.syncSuccess
                                : '${l10n.loginSuccess}: '
                                      '${config.lastSyncMessage ?? l10n.syncFailed}',
                          ),
                          behavior: SnackBarBehavior.floating,
                        ),
                      );
                    } else {
                      final error = ref.read(syncProvider).lastError;
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            cancelledByUser
                                ? l10n.loginCancelledLocalDataKept
                                : error ?? l10n.syncFailed,
                          ),
                          behavior: SnackBarBehavior.floating,
                        ),
                      );
                    }
                  },
          ),
        ),
      ],
    );
  }

  Widget _buildStatusBadge(
    ThemeData theme,
    SyncConfig syncConfig,
    AppLocalizations l10n,
  ) {
    final bool isOnline = syncConfig.isOnline;
    final bool isSyncing = syncConfig.isSyncing;
    final bool isConnected = syncConfig.isAuthenticated;

    // Da non connessi il badge non dice "Online" con il form aperto:
    // la sync è spenta finché non si collega un trasporto.
    final Color badgeColor = isSyncing
        ? theme.colorScheme.primary
        : !isConnected
        ? theme.colorScheme.onSurfaceVariant
        : (isOnline ? theme.successColor : theme.warningColor);

    final String statusText = isSyncing
        ? l10n.syncing
        : !isConnected
        ? l10n.notConnected
        : (isOnline ? l10n.online : l10n.offline);

    // Indicatore essenziale: il colore vive nel puntino, il testo resta
    // un'informazione secondaria. Niente pillola con bordo, tinta e testo
    // colorato tutti insieme.
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: badgeColor, shape: BoxShape.circle),
        ),
        const SizedBox(width: 7),
        Semantics(
          liveRegion: true,
          child: Text(
            statusText,
            style: theme.textTheme.labelMedium?.copyWith(
              color: (isOnline || !isConnected) && !isSyncing
                  ? theme.mutedTextColor
                  : badgeColor,
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildSyncTogglesCard(
    BuildContext context,
    ThemeData theme,
    SyncConfig syncConfig,
    AppLocalizations l10n,
  ) {
    final notifier = ref.read(syncProvider.notifier);

    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          l10n.manualSync,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        Text(
                          l10n.manualSyncDesc,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurface.withValues(
                              alpha: 0.6,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  FilledButton.tonalIcon(
                    icon: syncConfig.isSyncing
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.sync_rounded, size: 16),
                    label: Text(l10n.syncNow),
                    onPressed:
                        (syncConfig.isAuthenticated && !syncConfig.isSyncing)
                        ? () async {
                            final success = await notifier.triggerSync();
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    success
                                        ? l10n.syncSuccess
                                        : l10n.syncFailed,
                                  ),
                                  behavior: SnackBarBehavior.floating,
                                ),
                              );
                            }
                          }
                        : null,
                  ),
                ],
              ),
            ),

            const Divider(height: 1),

            SwitchListTile(
              secondary: const Icon(Icons.power_settings_new_rounded),
              title: Text(l10n.syncOnAppLaunch),
              subtitle: Text(l10n.syncOnAppLaunchDesc),
              value: syncConfig.syncOnAppLaunch,
              onChanged: syncConfig.isAuthenticated
                  ? (val) => notifier.setSyncOnAppLaunch(val)
                  : null,
            ),

            const Divider(height: 1),

            SwitchListTile(
              secondary: const Icon(Icons.pause_circle_outline_rounded),
              title: Text(l10n.syncOnAppLifecycle),
              subtitle: Text(l10n.syncOnAppLifecycleDesc),
              value: syncConfig.syncOnAppLifecycle,
              onChanged: syncConfig.isAuthenticated
                  ? (val) => notifier.setSyncOnAppLifecycle(val)
                  : null,
            ),

            const Divider(height: 1),

            SwitchListTile(
              secondary: const Icon(Icons.swap_horiz_rounded),
              title: Text(l10n.syncOnNoteSwitch),
              subtitle: Text(l10n.syncOnNoteSwitchDesc),
              value: syncConfig.syncOnNoteSwitch,
              onChanged: syncConfig.isAuthenticated
                  ? (val) => notifier.setSyncOnNoteSwitch(val)
                  : null,
            ),

            const Divider(height: 1),

            SwitchListTile(
              secondary: const Icon(Icons.timer_outlined),
              title: Text(l10n.syncOnInactivity),
              subtitle: Text(l10n.syncOnInactivityDesc),
              value: syncConfig.syncOnInactivity,
              onChanged: syncConfig.isAuthenticated
                  ? (val) => notifier.setSyncOnInactivity(val)
                  : null,
            ),

            if (syncConfig.syncOnInactivity) ...[
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 8,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          '${l10n.inactivityInterval}:',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.primaryContainer,
                            borderRadius: BorderRadius.circular(
                              AppTheme.radiusSmall,
                            ),
                          ),
                          child: Text(
                            '${syncConfig.inactivitySeconds} ${l10n.seconds}',
                            style: TextStyle(
                              color: theme.colorScheme.onPrimaryContainer,
                              fontWeight: FontWeight.w600,
                              fontSize: 11.5,
                            ),
                          ),
                        ),
                      ],
                    ),
                    Slider(
                      value: syncConfig.inactivitySeconds.toDouble(),
                      min: 10,
                      max: 120,
                      divisions: 22,
                      label: '${syncConfig.inactivitySeconds}s',
                      onChanged: syncConfig.isAuthenticated
                          ? (val) {
                              notifier.setInactivitySeconds(val.round());
                            }
                          : null,
                    ),
                    Padding(
                      padding: const EdgeInsets.only(left: 4),
                      child: Text(
                        l10n.inactivityMinDefault,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.mutedTextColor,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],

            const Divider(height: 1),

            // Posizionamento: ordine cartelle/note e criteri di ordinamento.
            SwitchListTile(
              secondary: const Icon(Icons.swap_vert_rounded),
              title: Text(l10n.syncOrdering),
              subtitle: Text(l10n.syncOrderingDesc),
              value: syncConfig.syncOrdering,
              onChanged: syncConfig.isAuthenticated
                  ? (val) => notifier.setSyncOrdering(val)
                  : null,
            ),

            if (syncConfig.isAuthenticated)
              Padding(
                padding: const EdgeInsets.only(left: 16, right: 16, bottom: 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: _resettingOrdering
                        ? null
                        : () => _confirmResetOrdering(context, l10n),
                    icon: _resettingOrdering
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.delete_outline_rounded, size: 16),
                    label: Text(l10n.deleteOrderingData),
                    style: TextButton.styleFrom(
                      foregroundColor: theme.dangerColor,
                      textStyle: theme.textTheme.bodySmall?.copyWith(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
