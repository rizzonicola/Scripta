import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../../core/constants/app_constants.dart';
import '../../../core/l10n/app_localizations.dart';
import '../../../core/services/secure_storage_provider.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/theme/color_schemes.dart';
import '../../../core/utils/server_url.dart';
import '../../sync/models/sync_config.dart';
import '../../sync/providers/sync_provider.dart';
import '../../sync/webdav/webdav_client.dart' show isValidWebDavFolderName;
import '../../sync/webdav/webdav_errors.dart'
    show WebDavConnectErrorRecovery, WebDavErrorKind;
import 'settings_section_header.dart';

/// Fasi leggibili del collegamento WebDAV mostrate sulla CTA.
enum _WebDavPhase { checking, syncing }

/// Matrice avvisi http non cifrato, dalla sola classificazione
/// dell'host (mai dal DNS): LAN/VPN in allowlist = ambra; nome o
/// indirizzo fuori allowlist (possibile internet pubblico) = rosso,
/// oppure bloccato dall'impostazione se la restrizione è attiva.
/// https e loopback = nessun avviso.
/// [rejected]: forma host ambigua/invalida fuori allowlist
/// (`3232235521`, `192.168.001.1`): rifiutata sempre, anche a
/// restrizione spenta — mai "bloccata dallo switch" (suggerirebbe
/// di spegnerlo) né "pubblica ammessa".
enum _HttpWarningKind { none, lan, public, blocked, rejected }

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
  final _webDavUrlFocus = FocusNode();
  final _webDavUsernameFocus = FocusNode();
  final _webDavPasswordFocus = FocusNode();
  final _webDavFolderFocus = FocusNode();
  String? _webDavUrlError;
  String? _webDavUsernameError;
  String? _webDavPasswordError;
  String? _webDavFolderError;

  /// Trasporto scelto nel selettore (solo da non connessi). Parte dal
  /// trasporto dell'ultima connessione, così dopo un Disconnetti WebDAV
  /// si resta sul form WebDAV.
  late SyncTransport _selectedTransport;

  /// Finché l'utente non tocca il selettore, la scelta segue lo stato
  /// del provider: l'init asincrono può scoprire il trasporto salvato
  /// dopo il primo frame e non deve restare selezionato il default.
  bool _transportChosenByUser = false;
  bool _webDavBusy = false;
  bool _backendBusy = false;
  _WebDavPhase? _webDavPhase;
  bool _webDavLongWait = false;
  Timer? _webDavWaitTimer;

  /// Attesa lunga residua: il timer si SOSPENDE mentre un dialog di
  /// conferma è aperto (l'utente sta decidendo, non sta aspettando la
  /// rete) e riprende col tempo rimasto, non da capo.
  Duration _webDavWaitRemaining = const Duration(seconds: 15);
  DateTime? _webDavWaitStartedAt;

  void _startWebDavWaitTimer() {
    _webDavWaitTimer?.cancel();
    _webDavWaitStartedAt = DateTime.now();
    _webDavWaitTimer = Timer(_webDavWaitRemaining, () {
      if (mounted && _webDavBusy) {
        setState(() => _webDavLongWait = true);
      }
    });
  }

  void _suspendWebDavWaitTimer() {
    final started = _webDavWaitStartedAt;
    if (started != null) {
      final elapsed = DateTime.now().difference(started);
      _webDavWaitRemaining = elapsed >= _webDavWaitRemaining
          ? Duration.zero
          : _webDavWaitRemaining - elapsed;
    }
    _webDavWaitTimer?.cancel();
    _webDavWaitTimer = null;
    _webDavWaitStartedAt = null;
  }

  void _resumeWebDavWaitTimer() {
    if (!_webDavBusy || _webDavLongWait) return;
    _startWebDavWaitTimer();
  }

  bool _appPasswordHelpExpanded = false;
  bool _webDavAdvancedExpanded = false;
  bool _disconnectingWebDav = false;
  bool _disconnectingBackend = false;
  bool _loggingOutAll = false;
  bool _resettingOrdering = false;
  bool _acceptingFullResync = false;
  bool _resettingWebDavState = false;

  /// Dialog di disattivazione protezione già aperto: niente dialog
  /// sovrapposti da tocchi ripetuti sullo switch controllato.
  bool _disableHttpDialogOpen = false;

  @override
  void initState() {
    super.initState();
    final syncConfig = ref.read(syncProvider);
    // Prefill rigorosamente per trasporto: l'URL/username backend non
    // finiscono nel form cloud e l'URL DAV (che contiene lo username
    // nel path) non finisce nel form backend. Per il cloud si ricava
    // solo l'indirizzo base, senza percorso DAV.
    _serverUrlController = TextEditingController(
      text: syncConfig.isWebDav ? '' : syncConfig.serverUrl,
    );
    _usernameController = TextEditingController(
      text: syncConfig.isWebDav ? '' : (syncConfig.username ?? ''),
    );
    _passwordController = TextEditingController();
    _selectedTransport = syncConfig.transport;
    // serverUrl è solo backend: mai usarlo come prefill cloud.
    _webDavUrlController = TextEditingController();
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
    _webDavUrlFocus.dispose();
    _webDavUsernameFocus.dispose();
    _webDavPasswordFocus.dispose();
    _webDavFolderFocus.dispose();
    _webDavWaitTimer?.cancel();
    super.dispose();
  }

  /// Destinazione da dichiarare prima dell'invio credenziali:
  /// `scheme://host[:porta]`, senza path (che può contenere username).
  static String _originForDisplay(String cleanedUrl) {
    final uri = Uri.parse(cleanedUrl);
    final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
    final port = uri.hasPort ? ':${uri.port}' : '';
    return '${uri.scheme}://$host$port';
  }

  /// Cartella del path DAV preciso, se l'indirizzo lo è già; null
  /// altrimenti. È l'unica cartella effettiva certa prima del probe.
  static String? _preciseDavFolder(String cleanedUrl) {
    final segments = Uri.parse(cleanedUrl).pathSegments
        .where((s) => s.isNotEmpty)
        .toList();
    for (var i = 0; i + 3 < segments.length; i++) {
      if (segments[i] == 'remote.php' &&
          segments[i + 1] == 'dav' &&
          segments[i + 2] == 'files') {
        return segments.length > i + 4 ? segments.last : null;
      }
    }
    for (var i = 0; i + 1 < segments.length; i++) {
      if (segments[i] == 'remote.php' && segments[i + 1] == 'webdav') {
        return segments.length > i + 2 ? segments.last : null;
      }
    }
    return null;
  }

  /// Vero se l'indirizzo è già un path DAV preciso
  /// (`…/remote.php/dav/files/<user>` o legacy `…/remote.php/webdav`),
  /// con o senza cartella finale.
  static bool _isPreciseDavPath(String cleanedUrl) {
    final segments = Uri.parse(cleanedUrl).pathSegments
        .where((s) => s.isNotEmpty)
        .toList();
    for (var i = 0; i + 1 < segments.length; i++) {
      if (segments[i] != 'remote.php') continue;
      if (segments[i + 1] == 'webdav') return true;
      if (i + 2 < segments.length &&
          segments[i + 1] == 'dav' &&
          segments[i + 2] == 'files') {
        return true;
      }
    }
    return false;
  }

  /// Cartella effettiva dichiarata nel dialog credenziali: path DAV
  /// preciso = cartella nel path; path DAV preciso SENZA cartella
  /// (`…/dav/files/<user>`, `…/remote.php/webdav`) = la cartella
  /// richiesta, che la discovery aggiunge — mai lo username o
  /// `webdav` dichiarati come cartella. URL generico con path (es.
  /// `https://host/dav/Note`): l'ultimo segmento è una cartella
  /// precisa candidata — se contiene già la libreria vince lei, non
  /// il campo avanzato — quindi si dichiarano entrambe, mai solo la
  /// richiesta. L'anteprima post-probe mostra poi quella effettiva.
  static String _effectiveFolderForDisplay(
    String cleanedUrl,
    String requestedFolder,
  ) {
    final precise = _preciseDavFolder(cleanedUrl);
    if (precise != null) return precise;
    if (_isPreciseDavPath(cleanedUrl)) return requestedFolder;
    final segments = Uri.parse(cleanedUrl).pathSegments
        .where((s) => s.isNotEmpty)
        .toList();
    if (segments.isNotEmpty && segments.last != requestedFolder) {
      return '${segments.last} / $requestedFolder';
    }
    return requestedFolder;
  }

  ButtonStyle _dialogTextButtonStyle({
    Color? foregroundColor,
    Color? disabledForegroundColor,
  }) => TextButton.styleFrom(
    foregroundColor: foregroundColor,
    disabledForegroundColor: disabledForegroundColor,
    minimumSize: const Size(64, 48),
    padding: const EdgeInsets.symmetric(horizontal: 16),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );

  ButtonStyle _dialogFilledButtonStyle({
    Color? backgroundColor,
    Color? foregroundColor,
  }) => FilledButton.styleFrom(
    backgroundColor: backgroundColor,
    foregroundColor: foregroundColor,
    minimumSize: const Size(64, 48),
    padding: const EdgeInsets.symmetric(horizontal: 16),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );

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
            style: _dialogTextButtonStyle(),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.cancel),
          ),
          TextButton(
            style: _dialogTextButtonStyle(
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
    // WebDAV con sincronizzazione posizionamento spenta: il reset
    // non verrebbe pubblicato nel manifest, quindi niente conferma
    // né chiamata al provider (che ha la stessa guardia): si chiede
    // di riattivare il toggle. Il backend invece cancella il blob
    // lato server anche a toggle spento, comportamento invariato.
    final config = ref.read(syncProvider);
    if (config.isWebDav && !config.syncOrdering) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.orderingResetSyncOrderingOff),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    final confirmed = await _confirmDestructiveAction(
      context,
      l10n,
      title: l10n.deleteOrderingDataConfirmTitle,
      message: l10n.deleteOrderingDataConfirmMessage,
      action: l10n.deleteOrderingDataAction,
    );
    if (!confirmed) return;

    setState(() => _resettingOrdering = true);
    var ok = false;
    try {
      ok = await ref.read(syncProvider.notifier).resetOrdering();
    } catch (_) {
      ok = false;
    } finally {
      // Busy sempre rilasciato, anche su eccezione.
      if (mounted) setState(() => _resettingOrdering = false);
    }
    if (!mounted || !context.mounted) return;

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? l10n.orderingDataDeleted
              // Toggle spento nella finestra di conferma: stesso
              // messaggio della guardia, non un fallimento generico.
              : (ref.read(syncProvider).isWebDav &&
                        !ref.read(syncProvider).syncOrdering
                    ? l10n.orderingResetSyncOrderingOff
                    : l10n.orderingResetFailed),
        ),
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
    var revoked = false;
    try {
      revoked = await ref.read(syncProvider.notifier).logoutAllDevices();
    } catch (_) {
      revoked = false;
    } finally {
      // Busy sempre rilasciato, anche su eccezione.
      if (mounted) setState(() => _loggingOutAll = false);
    }
    if (!mounted || !context.mounted) return;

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
                    l10n.fullResyncConfirmTitle,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurface,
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
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurface,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                TextButton(
                  style: _dialogTextButtonStyle(),
                  onPressed: (_acceptingFullResync || _resettingWebDavState)
                      ? null
                      : () => ref
                            .read(syncProvider.notifier)
                            .dismissPendingFullResync(),
                  child: Text(l10n.fullResyncKeepLocalAction),
                ),
                FilledButton(
                  style: _dialogFilledButtonStyle(
                    backgroundColor: theme.dangerColor,
                    foregroundColor: theme.colorScheme.onError,
                  ),
                  onPressed: (_acceptingFullResync || _resettingWebDavState)
                      ? null
                      : () async {
                          setState(() => _acceptingFullResync = true);
                          var ok = false;
                          try {
                            ok = await ref
                                .read(syncProvider.notifier)
                                .acceptPendingFullResync();
                          } catch (_) {
                            ok = false;
                          } finally {
                            // Busy sempre rilasciato, anche su eccezione.
                            if (mounted) {
                              setState(() => _acceptingFullResync = false);
                            }
                          }
                          if (!mounted || !context.mounted) return;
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
      ),
    );
  }

  /// Riquadro di recupero per un blocco di integrità dello stato
  /// WebDAV (stato locale corrotto/futuro/incoerente, libreria
  /// remota regredita): la causa è nel messaggio della card, qui
  /// l'unica via d'uscita esplicita. Stessa anatomia del riquadro
  /// full_resync; nessuna azione automatica.
  Widget _buildWebDavStateRecovery(
    BuildContext context,
    ThemeData theme,
    AppLocalizations l10n,
    SyncConfig syncConfig,
  ) {
    final busy =
        _resettingWebDavState ||
        _acceptingFullResync ||
        _disconnectingWebDav ||
        syncConfig.isSyncing;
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
                    l10n.webdavStateRecoveryTitle,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurface,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              l10n.webdavStateRecoveryMessage,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurface,
              ),
            ),
            const SizedBox(height: 8),
            FilledButton(
              style: _dialogFilledButtonStyle(
                backgroundColor: theme.dangerColor,
                foregroundColor: theme.colorScheme.onError,
              ),
              onPressed: busy
                  ? null
                  : () => _confirmWebDavStateRecoveryAction(l10n),
              child: _resettingWebDavState
                  ? SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: theme.colorScheme.onError,
                      ),
                    )
                  : Text(l10n.webdavStateRecoveryAction),
            ),
          ],
        ),
      ),
    );
  }

  /// Conferma del reset di recupero: dichiara cosa viene azzerato
  /// (solo stato sync locale), cosa no (note/allegati ovunque) e i
  /// rischi del primo sync successivo (copie di conflitto,
  /// resurrezioni, guardia massa ancora attiva). Annullare non
  /// tocca nulla. Usata sia dalla card (già connessi) sia dal
  /// flusso di collegamento (stato bloccato scoperto in anteprima).
  Future<bool> _confirmWebDavStateRecovery(AppLocalizations l10n) async {
    if (!mounted) return false;
    return _confirmDestructiveAction(
      context,
      l10n,
      title: l10n.webdavStateRecoveryConfirmTitle,
      message: l10n.webdavStateRecoveryConfirmMessage,
      action: l10n.webdavStateRecoveryConfirmAction,
    );
  }

  /// Azione di recupero dalla card: dialog di conferma, poi reset
  /// del solo stato base e giro di ripartenza nel provider. Busy
  /// sempre rilasciato anche su eccezione; niente doppi tap.
  Future<void> _confirmWebDavStateRecoveryAction(AppLocalizations l10n) async {
    if (_resettingWebDavState || _acceptingFullResync) return;
    final confirmed = await _confirmWebDavStateRecovery(l10n);
    if (!confirmed || !mounted) return;
    setState(() => _resettingWebDavState = true);
    var ok = false;
    try {
      ok = await ref
          .read(syncProvider.notifier)
          .resetWebDavSyncStateForRecovery();
    } catch (_) {
      ok = false;
    } finally {
      if (mounted) setState(() => _resettingWebDavState = false);
    }
    if (!mounted) return;
    // Guardia massa scattata sul giro di ripartenza: il riquadro di
    // conferma spiega già tutto, niente snackbar fuorviante.
    if (ref.read(syncProvider.notifier).pendingFullResync != null) return;
    final detail = ok ? null : _cardMessage(l10n, ref.read(syncProvider))?.text;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(ok ? l10n.syncSuccess : detail ?? l10n.syncFailed),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  /// Riquadro avviso condiviso: stessa anatomia per avviso LAN
  /// (ambra), pubblico/bloccato/protezione disattivata (rossi,
  /// dangerColor). Titolo e testo in onSurface (textPrimary, contrasto
  /// AA su ogni palette anche sul fondo tinto): la gravità la portano
  /// icona e bordo colorati, non un testo ambra/rosso a basso
  /// contrasto, e niente override a 12px. liveRegion: quando compare
  /// o cambia lo screen reader lo annuncia senza doverlo cercare.
  Widget _buildWarningBox(
    ThemeData theme, {
    required String title,
    required String message,
    required Color color,
    IconData icon = Icons.warning_amber_rounded,
    // Nei dialog niente liveRegion: il dialog annuncia già titolo e
    // contenuto, e più riquadri live in fila (dialog di
    // disattivazione) farebbero leggere tutto a raffica.
    bool liveRegion = true,
    // Pericolo principale del dialog di disattivazione: stesso
    // riquadro, titolo e icona più grandi perché si legga per primo.
    bool emphasized = false,
  }) {
    return Semantics(
      liveRegion: liveRegion,
      child: Container(
        padding: EdgeInsets.all(emphasized ? 14 : 12),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(AppTheme.radiusSmall),
          border: Border.all(color: color.withValues(alpha: 0.65)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: emphasized ? 22 : 18, color: color),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    title,
                    style:
                        (emphasized
                                ? theme.textTheme.titleMedium
                                : theme.textTheme.bodyMedium)
                            ?.copyWith(
                              color: theme.colorScheme.onSurface,
                              fontWeight: FontWeight.bold,
                            ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              message,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurface,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Classificazione avviso per un URL (anche parziale, mentre si
  /// digita): fuori allowlist locale = pubblico possibile, o bloccato
  /// se la restrizione è attiva; in allowlist non-loopback = LAN/VPN;
  /// https, loopback e testo senza host http = nessuno.
  _HttpWarningKind _httpWarningKindForUrl(
    String text, {
    required bool restrictHttpToLocalNetwork,
  }) {
    // Forma rifiutata sempre, in entrambe le posizioni dello switch.
    if (isHttpAmbiguousHostForm(text)) return _HttpWarningKind.rejected;
    if (isHttpOutsideLocalAllowlist(text)) {
      return restrictHttpToLocalNetwork
          ? _HttpWarningKind.blocked
          : _HttpWarningKind.public;
    }
    if (isUnencryptedHttpServerUrl(text)) return _HttpWarningKind.lan;
    return _HttpWarningKind.none;
  }

  /// Come [_httpWarningKindForUrl] ma da host nudo + flag http non
  /// cifrato tipizzato (card WebDAV connessa, anteprima: l'URL DAV
  /// intero non arriva in UI). Host ignoto con flag attivo: rosso
  /// pubblico, mai un falso "rete locale".
  _HttpWarningKind _httpWarningKindForHost(
    String? host, {
    required bool isUnencryptedHttp,
    required bool restrictHttpToLocalNetwork,
  }) {
    if (!isUnencryptedHttp) return _HttpWarningKind.none;
    if (host == null || host.isEmpty) {
      return restrictHttpToLocalNetwork
          ? _HttpWarningKind.blocked
          : _HttpWarningKind.public;
    }
    final authority = host.contains(':') && !host.startsWith('[')
        ? '[$host]'
        : host;
    return _httpWarningKindForUrl(
      'http://$authority',
      restrictHttpToLocalNetwork: restrictHttpToLocalNetwork,
    );
  }

  /// Riquadro per [kind]: LAN ambra, pubblico rosso "possibile
  /// internet pubblico", bloccato rosso che nomina lo switch (variante
  /// [connected] per la card già connessa a restrizione riattivata).
  Widget? _buildHttpWarning(
    ThemeData theme,
    AppLocalizations l10n, {
    required _HttpWarningKind kind,
    bool webDav = false,
    bool connected = false,
    bool liveRegion = true,
  }) {
    return switch (kind) {
      _HttpWarningKind.none => null,
      _HttpWarningKind.lan => _buildWarningBox(
        theme,
        title: webDav
            ? l10n.webdavLanHttpWarningTitle
            : l10n.lanHttpWarningTitle,
        message: webDav
            ? l10n.webdavLanHttpWarningMessage
            : l10n.lanHttpWarningMessage,
        color: theme.warningColor,
        liveRegion: liveRegion,
      ),
      _HttpWarningKind.public => _buildWarningBox(
        theme,
        title: webDav
            ? l10n.webdavPublicHttpWarningTitle
            : l10n.publicHttpWarningTitle,
        message: webDav
            ? l10n.webdavPublicHttpWarningMessage
            : l10n.publicHttpWarningMessage,
        color: theme.dangerColor,
        icon: Icons.gpp_bad_outlined,
        liveRegion: liveRegion,
      ),
      _HttpWarningKind.blocked => _buildWarningBox(
        theme,
        title: connected
            ? l10n.connectedHttpBlockedTitle
            : l10n.httpBlockedBySettingHintTitle,
        message: connected
            ? l10n.connectedHttpBlockedMessage
            : l10n.httpBlockedBySettingHintMessage,
        color: theme.dangerColor,
        icon: Icons.gpp_bad_outlined,
        liveRegion: liveRegion,
      ),
      _HttpWarningKind.rejected => _buildWarningBox(
        theme,
        title: l10n.httpAmbiguousFormTitle,
        message: l10n.httpAmbiguousFormMessage,
        color: theme.dangerColor,
        icon: Icons.gpp_bad_outlined,
        liveRegion: liveRegion,
      ),
    };
  }

  /// Avviso sotto il campo URL dei form, mentre si digita, per
  /// entrambi i trasporti (incluso IP pubblico numerico): matrice
  /// [_HttpWarningKind] secondo lo switch sicurezza.
  Widget _buildFormUrlWarning(
    ThemeData theme,
    AppLocalizations l10n, {
    required String text,
    required bool restrictHttpToLocalNetwork,
    bool webDav = false,
  }) {
    final warning = _buildHttpWarning(
      theme,
      l10n,
      kind: _httpWarningKindForUrl(
        text,
        restrictHttpToLocalNetwork: restrictHttpToLocalNetwork,
      ),
      webDav: webDav,
    );
    if (warning == null) return const SizedBox.shrink();
    return Padding(padding: const EdgeInsets.only(top: 12), child: warning);
  }

  /// Conferma esplicita prima di inviare credenziali a un server http
  /// non cifrato: ambra per LAN/VPN, rossa grave per nome/pubblico
  /// (possibile internet pubblico) con Annulla prominente e autofocus.
  Future<bool> _confirmUnencryptedHttpConnection(
    AppLocalizations l10n, {
    required bool public,
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        icon: Icon(
          public ? Icons.gpp_bad_outlined : Icons.warning_amber_rounded,
          color: public
              ? Theme.of(dialogContext).dangerColor
              : Theme.of(dialogContext).warningColor,
        ),
        title: Text(
          public ? l10n.publicHttpWarningTitle : l10n.lanHttpWarningTitle,
        ),
        content: Text(
          public ? l10n.publicHttpWarningMessage : l10n.lanHttpWarningMessage,
        ),
        actions: public
            ? [
                FilledButton(
                  autofocus: true,
                  style: _dialogFilledButtonStyle(),
                  onPressed: () => Navigator.of(dialogContext).pop(false),
                  child: Text(l10n.cancel),
                ),
                TextButton(
                  style: _dialogTextButtonStyle(
                    foregroundColor: Theme.of(dialogContext).dangerColor,
                  ),
                  onPressed: () => Navigator.of(dialogContext).pop(true),
                  child: Text(l10n.lanHttpConfirmAction),
                ),
              ]
            : [
                TextButton(
                  style: _dialogTextButtonStyle(),
                  onPressed: () => Navigator.of(dialogContext).pop(false),
                  child: Text(l10n.cancel),
                ),
                FilledButton(
                  style: _dialogFilledButtonStyle(),
                  onPressed: () => Navigator.of(dialogContext).pop(true),
                  child: Text(l10n.lanHttpConfirmAction),
                ),
              ],
      ),
    );
    return confirmed == true && mounted;
  }

  /// Card SICUREZZA: switch "Blocca HTTP non cifrato verso nomi di
  /// server e indirizzi pubblici". Azionabile anche da disconnessi
  /// (serve prima di collegarsi in http fuori allowlist), a
  /// differenza dei trigger di sincronizzazione. Sottotitolo =
  /// conseguenza dello stato corrente, annunciato con lo switch.
  /// Switch controllato, mai ottimistico: spegnerlo apre il dialog di
  /// conferma e il valore cambia solo se l'utente conferma e il
  /// provider persiste; annullare lascia tutto com'era.
  Widget _buildSecurityCard(
    ThemeData theme,
    SyncConfig syncConfig,
    AppLocalizations l10n,
  ) {
    final blocked = syncConfig.restrictHttpToLocalNetwork;
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          children: [
            SwitchListTile(
              secondary: Icon(
                blocked ? Icons.shield_outlined : Icons.gpp_bad_outlined,
                color: blocked ? null : theme.dangerColor,
              ),
              title: Text(l10n.blockUnencryptedHttpTitle),
              subtitle: Text(
                blocked
                    ? l10n.blockUnencryptedHttpOnDesc
                    : l10n.blockUnencryptedHttpOffDesc,
              ),
              value: blocked,
              onChanged: (value) => _onBlockUnencryptedHttpChanged(value, l10n),
            ),
            if (!blocked)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                child: _buildWarningBox(
                  theme,
                  title: l10n.blockUnencryptedHttpOffWarningTitle,
                  message: l10n.blockUnencryptedHttpOffWarningMessage,
                  color: theme.dangerColor,
                  icon: Icons.gpp_bad_outlined,
                  // Niente liveRegion: il sottotitolo dello switch
                  // annuncia già la conseguenza dello stato spento;
                  // il riquadro persistente resta leggibile in
                  // ordine senza doppia annunciazione.
                  liveRegion: false,
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// Riattivazione immediata, senza dialog. Disattivazione solo
  /// dopo il dialog rosso, ogni volta: nessuna conferma nel core,
  /// il provider persiste subito il valore confermato qui.
  /// Persistenza fallita in entrambe le direzioni: errore visibile
  /// localizzato, mai annullamento silenzioso dell'azione di
  /// sicurezza (disattivazione annullata/protezione attiva solo in
  /// sessione lo dichiara il messaggio).
  Future<void> _onBlockUnencryptedHttpChanged(
    bool value,
    AppLocalizations l10n,
  ) async {
    final notifier = ref.read(syncProvider.notifier);
    if (value) {
      final persisted = await notifier.setRestrictHttpToLocalNetwork(true);
      if (!persisted && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(l10n.blockUnencryptedHttpEnablePersistFailed),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    if (_disableHttpDialogOpen) return;
    _disableHttpDialogOpen = true;
    try {
      final confirmed = await _confirmDisableBlockUnencryptedHttp(l10n);
      if (confirmed && mounted) {
        final persisted = await notifier.setRestrictHttpToLocalNetwork(false);
        if (!persisted && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(l10n.blockUnencryptedHttpDisablePersistFailed),
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
      }
    } finally {
      _disableHttpDialogOpen = false;
    }
  }

  /// Dialog di disattivazione, a ogni disattivazione. Gerarchia:
  /// pericolo principale per primo nel riquadro rosso enfatizzato
  /// (credenziali/note/allegati in chiaro su internet, lettura,
  /// copia e modifica), conseguenze essenziali in punti brevi
  /// (impersonificazione senza garanzia di identità; entrambi i
  /// trasporti, ogni indirizzo http presente/futuro finché non si
  /// riattiva), dettaglio secondario sotto il divisore
  /// (reindirizzamento https che non protegge la richiesta già
  /// inviata). Annulla è l'azione primaria con autofocus, sempre
  /// premibile subito; la conferma (TextButton danger nominato per
  /// effetto, target 48dp) resta disabilitata per 5 secondi dal
  /// primo frame del dialog visibile, con countdown visivo nel
  /// pulsante (alpha 0,68 da disabilitato: leggibile, ma inattivo).
  /// Per lo screen reader l'etichetta in attesa è statica (attendi
  /// 5 secondi, leggi gli avvisi): nessun annuncio a ogni secondo,
  /// un solo annuncio liveRegion allo scadere, quando la conferma
  /// si abilita, senza spostare il focus. Chiudere e riaprire fa
  /// ripartire il timer da capo: nessuna scorciatoia, lo switch
  /// resta attivo finché non si conferma. Contenuto scorrevole a
  /// textScale alto.
  Future<bool> _confirmDisableBlockUnencryptedHttp(
    AppLocalizations l10n,
  ) async {
    final theme = Theme.of(context);
    Widget consequence(IconData icon, String title, String message) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 20, color: theme.dangerColor),
        const SizedBox(width: 10),
        Expanded(
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: '$title\n',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurface,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                TextSpan(
                  text: message,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurface,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
    // Countdown posseduto dal widget del dialog (_CountdownDialog):
    // notifier e timer si smaltiscono con lo State, dopo l'animazione
    // di uscita, mai mentre i ValueListenableBuilder sono ancora in
    // albero. Guardia doppio pop: un secondo tap (conferma o annulla)
    // nella finestra di uscita non deve chiudere la route sotto.
    // Barrier e back chiudono senza passare da qui (popped resta
    // falso), quindi non basta il flag: si poppa solo se la route
    // del dialog è ancora quella corrente.
    var popped = false;
    void popOnce(BuildContext dialogContext, bool value) {
      if (popped) return;
      if (!(ModalRoute.of(dialogContext)?.isCurrent ?? false)) return;
      popped = true;
      Navigator.of(dialogContext).pop(value);
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => _CountdownDialog(
        builder: (dialogContext, secondsLeft) => AlertDialog(
          // scrollable: a 320dp/textScale alto titolo+contenuto
          // scorrono e le azioni restano visibili, senza overflow.
          scrollable: true,
          icon: Icon(
            Icons.warning_amber_rounded,
            color: Theme.of(dialogContext).dangerColor,
          ),
          title: Text(l10n.blockUnencryptedHttpDisableTitle),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildWarningBox(
                theme,
                title: l10n.blockUnencryptedHttpDisableClearTextTitle,
                message: l10n.blockUnencryptedHttpDisableClearTextMessage,
                color: theme.dangerColor,
                liveRegion: false,
                emphasized: true,
              ),
              const SizedBox(height: 16),
              consequence(
                Icons.gpp_bad_outlined,
                l10n.blockUnencryptedHttpDisableImpersonationTitle,
                l10n.blockUnencryptedHttpDisableImpersonationMessage,
              ),
              const SizedBox(height: 12),
              consequence(
                Icons.public_outlined,
                l10n.blockUnencryptedHttpDisableScopeTitle,
                l10n.blockUnencryptedHttpDisableScopeMessage,
              ),
              const SizedBox(height: 16),
              const Divider(height: 1),
              const SizedBox(height: 12),
              Text(
                l10n.blockUnencryptedHttpDisableDetailTitle,
                style: theme.textTheme.labelLarge?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 4),
              Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text:
                          '${l10n.blockUnencryptedHttpDisableRedirectTitle}\n',
                      // Dettaglio secondario attenuato rispetto
                      // alle conseguenze principali (onSurface):
                      // titolo e messaggio in onSurfaceVariant.
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    TextSpan(
                      text: l10n.blockUnencryptedHttpDisableRedirectMessage,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          actions: [
            FilledButton(
              autofocus: true,
              style: _dialogFilledButtonStyle(),
              onPressed: () => popOnce(dialogContext, false),
              child: Text(l10n.cancel),
            ),
            // Unico annuncio screen reader, allo scadere: la
            // liveRegion (azione a dimensione zero, fuori dal
            // pulsante per non alterarne etichetta e layout)
            // passa da vuota al messaggio una sola volta; in
            // attesa resta vuota, nessuna raffica ogni secondo.
            ValueListenableBuilder<int>(
              valueListenable: secondsLeft,
              builder: (context, left, _) => Semantics(
                container: true,
                liveRegion: true,
                label: left == 0
                    ? l10n.blockUnencryptedHttpDisableReadySemantics
                    : '',
                child: const SizedBox.shrink(),
              ),
            ),
            ValueListenableBuilder<int>(
              valueListenable: secondsLeft,
              builder: (context, left, _) {
                final ready = left == 0;
                final danger = Theme.of(dialogContext).dangerColor;
                return TextButton(
                  style: _dialogTextButtonStyle(
                    foregroundColor: danger,
                    // Disabilitato leggibile in ogni palette:
                    // onSurface attenuato (mutedTextColor, AA anche
                    // su Nord/Warm Paper dove il danger a alpha
                    // ridotta scende sotto 4.5:1), chiaramente
                    // inattivo rispetto al danger pieno da attivo.
                    disabledForegroundColor: Theme.of(dialogContext)
                        .mutedTextColor,
                  ),
                  onPressed: ready ? () => popOnce(dialogContext, true) : null,
                  child: Text(
                    ready
                        ? l10n.blockUnencryptedHttpDisableAction
                        : l10n.blockUnencryptedHttpDisableActionWait(left),
                    // Etichetta statica in attesa: il countdown
                    // visivo non viene annunciato ogni secondo.
                    semanticsLabel: ready
                        ? null
                        : l10n.blockUnencryptedHttpDisableWaitSemantics,
                    textAlign: TextAlign.center,
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
    return confirmed == true && mounted;
  }

  @override
  Widget build(BuildContext context) {
    final syncConfig = ref.watch(syncProvider);
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context);

    // Race init: il provider può scoprire trasporto/identità salvati
    // dopo il primo frame. Finché l'utente non sceglie un segmento, il
    // selettore segue lo stato; i prefill riempiono solo campi vuoti e
    // solo dal trasporto corrispondente (mai backend <-> cloud).
    ref.listen<SyncConfig>(syncProvider, (previous, next) {
      if (!mounted) return;
      if (next.isWebDav) {
        // Niente prefill indirizzo cloud da serverUrl (solo backend).
        if (_webDavUsernameController.text.isEmpty &&
            (next.username?.isNotEmpty ?? false)) {
          _webDavUsernameController.text = next.username!;
        }
        final folder = next.webdavFolder;
        if (folder != null &&
            folder.isNotEmpty &&
            (_webDavFolderController.text.isEmpty ||
                _webDavFolderController.text == 'Scripta')) {
          _webDavFolderController.text = folder;
        }
      } else {
        if (_serverUrlController.text.isEmpty && next.serverUrl.isNotEmpty) {
          _serverUrlController.text = next.serverUrl;
        }
        if (_usernameController.text.isEmpty &&
            (next.username?.isNotEmpty ?? false)) {
          _usernameController.text = next.username!;
        }
      }
      if (!_transportChosenByUser && _selectedTransport != next.transport) {
        setState(() => _selectedTransport = next.transport);
      }
    });

    return AutofillGroup(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SettingsSectionHeader(l10n.accountServerSection),
          _buildAccountCard(context, theme, syncConfig, l10n),

          const SizedBox(height: 24),

          SettingsSectionHeader(l10n.syncSecuritySection),
          _buildSecurityCard(theme, syncConfig, l10n),

          const SizedBox(height: 24),

          SettingsSectionHeader(l10n.syncTogglesSection),
          _buildSyncTogglesCard(context, theme, syncConfig, l10n),
        ],
      ),
    );
  }

  /// Unico messaggio della card, localizzato dal motivo tipizzato
  /// ([SyncConfig.lastSyncMessageReason]): nessuna inferenza da
  /// quota/autenticazione/storage e nessuna duplicazione con i
  /// riquadri dedicati (quota, full_resync in attesa). Il testo grezzo
  /// resta solo come fallback backend senza motivo (conteggi
  /// full_resync/orologio server); per WebDAV mai testo grezzo.
  ({String text, SyncMessageKind kind})? _cardMessage(
    AppLocalizations l10n,
    SyncConfig syncConfig,
  ) {
    final reason = syncConfig.lastSyncMessageReason;
    final hasTypedWebDavError =
        syncConfig.isWebDav &&
        (syncConfig.webdavErrorKind != null ||
            syncConfig.webdavConnectError != null);
    final hasRaw =
        syncConfig.lastSyncMessage != null || syncConfig.lastError != null;
    if (reason == null &&
        syncConfig.lastSyncMessageKind == null &&
        !hasRaw &&
        !hasTypedWebDavError) {
      return null;
    }
    final kind =
        syncConfig.lastSyncMessageKind ??
        (syncConfig.lastError != null || hasTypedWebDavError
            ? SyncMessageKind.error
            : SyncMessageKind.info);
    // Riquadri dedicati sotto: niente duplicato nella card.
    if (reason == SyncMessageReason.quota && syncConfig.quotaExceeded) {
      return null;
    }
    if (kind == SyncMessageKind.warning &&
        ref.read(syncProvider.notifier).pendingFullResync != null) {
      return null;
    }
    if (reason != null) {
      final text = switch (reason) {
        SyncMessageReason.cancelled =>
          syncConfig.isWebDav
              ? l10n.syncCancelledLocalDataKept
              : l10n.loginCancelledLocalDataKept,
        SyncMessageReason.pending => l10n.syncCompletedWithPending,
        SyncMessageReason.memoryOnly => l10n.webdavMemoryOnlyNotice,
        SyncMessageReason.quota =>
          syncConfig.isWebDav
              ? l10n.webdav_error_quotaExceeded
              : l10n.quotaExceededSnack,
        SyncMessageReason.auth =>
          syncConfig.isWebDav
              ? _webDavErrorText(l10n, syncConfig)
              : l10n.syncErrorSessionExpired,
        SyncMessageReason.fullResyncKept => l10n.syncFullResyncKept,
        SyncMessageReason.accountBlocked => l10n.syncErrorAccountBlocked,
        SyncMessageReason.rateLimited => l10n.syncErrorRateLimited,
        SyncMessageReason.rejected => l10n.syncRejectedGeneric,
        SyncMessageReason.invalidResponse => l10n.syncErrorInvalidResponseShort,
        SyncMessageReason.localError => l10n.syncLocalError,
        SyncMessageReason.serverBusy => l10n.syncErrorServerBusy,
        SyncMessageReason.serverError => l10n.syncServerError,
        SyncMessageReason.unreachable => l10n.syncErrorConnection,
        SyncMessageReason.localNetworkPermission =>
          l10n.syncErrorLocalNetworkPermission,
        // Dettaglio specifico già localizzato (schema/componenti/http
        // pubblico) in lastError; fallback generico URL se manca.
        SyncMessageReason.invalidUrl =>
          (syncConfig.lastError?.isNotEmpty ?? false)
              ? syncConfig.lastError!
              : l10n.syncErrorUrlScheme,
        SyncMessageReason.internalError => l10n.webdav_error_internal,
        SyncMessageReason.disconnectFailed => l10n.webdavDisconnectFailed,
        SyncMessageReason.httpBlockedBySetting =>
          l10n.syncErrorHttpBlockedBySetting,
      };
      return (text: text, kind: kind);
    }
    if (syncConfig.isWebDav) {
      final text = switch (kind) {
        SyncMessageKind.error => _webDavErrorText(l10n, syncConfig),
        SyncMessageKind.success => l10n.syncSuccess,
        SyncMessageKind.info => l10n.syncing,
        // Warning senza motivo: lo spiega il riquadro dedicato.
        SyncMessageKind.warning => null,
      };
      return text == null ? null : (text: text, kind: kind);
    }
    if (kind == SyncMessageKind.success) {
      return (text: l10n.syncSuccess, kind: kind);
    }
    if (kind == SyncMessageKind.info) {
      return (text: l10n.syncing, kind: kind);
    }
    final raw = kind == SyncMessageKind.error
        ? (syncConfig.lastError ?? syncConfig.lastSyncMessage)
        : (syncConfig.lastSyncMessage ?? syncConfig.lastError);
    if (raw == null || raw.isEmpty) return null;
    return (text: raw, kind: kind);
  }

  /// Riga quota corretta anche parziale: uso/totale solo se entrambi
  /// noti, altrimenti solo uso o solo disponibile dichiarati. Mai
  /// 0/totale né uso/uso inventati.
  String? _quotaLine(AppLocalizations l10n, SyncConfig syncConfig) {
    if (syncConfig.quotaUsageKnown &&
        syncConfig.quotaTotalKnown &&
        syncConfig.storageQuotaBytes > 0) {
      return '${l10n.storageUsageLabel}: '
          '${_formatBytes(syncConfig.storageUsageBytes)} / '
          '${_formatBytes(syncConfig.storageQuotaBytes)}';
    }
    if (syncConfig.quotaUsageKnown && syncConfig.isWebDav) {
      return l10n.webdavPreviewQuotaUsed(
        _formatBytes(syncConfig.storageUsageBytes),
      );
    }
    if (syncConfig.storageAvailableBytes != null) {
      return l10n.webdavPreviewQuotaAvailable(
        _formatBytes(syncConfig.storageAvailableBytes!),
      );
    }
    if (syncConfig.quotaUsageKnown && syncConfig.storageUsageBytes > 0) {
      return '${l10n.storageUsageLabel}: '
          '${_formatBytes(syncConfig.storageUsageBytes)}';
    }
    return null;
  }

  Widget _buildCardMessage(
    ThemeData theme,
    ({String text, SyncMessageKind kind}) message,
  ) {
    final color = switch (message.kind) {
      SyncMessageKind.error => theme.dangerColor,
      SyncMessageKind.warning => theme.warningColor,
      SyncMessageKind.success ||
      SyncMessageKind.info => theme.colorScheme.primary,
    };
    final icon = switch (message.kind) {
      SyncMessageKind.error => Icons.error_outline_rounded,
      SyncMessageKind.warning => Icons.warning_amber_rounded,
      SyncMessageKind.success => Icons.check_circle_outline_rounded,
      SyncMessageKind.info => Icons.sync_rounded,
    };
    final quiet =
        message.kind == SyncMessageKind.success ||
        message.kind == SyncMessageKind.info;
    // liveRegion: esito/errore annunciato quando compare o cambia.
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: quiet
            ? EdgeInsets.zero
            : const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: quiet
            ? null
            : BoxDecoration(
                color: color.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(AppTheme.radiusSmall),
                border: message.kind == SyncMessageKind.error
                    ? Border.all(color: color.withValues(alpha: 0.35))
                    : null,
              ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 15, color: color),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                message.text,
                // Errore/avviso: testo onSurface (AA su ogni palette),
                // gravità da icona/bordo; niente override a 12px.
                style: theme.textTheme.bodySmall?.copyWith(
                  color: quiet
                      ? theme.mutedTextColor
                      : theme.colorScheme.onSurface,
                  fontWeight: quiet ? null : FontWeight.w500,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAccountCard(
    BuildContext context,
    ThemeData theme,
    SyncConfig syncConfig,
    AppLocalizations l10n,
  ) {
    final cardMessage = _cardMessage(l10n, syncConfig);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            LayoutBuilder(
              builder: (context, constraints) {
                final lastSync = syncConfig.lastSyncTime == null
                    ? null
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.history_rounded,
                            size: 15,
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 4),
                          Flexible(
                            child: Text(
                              '${l10n.lastSync}: ${_formatTimestamp(syncConfig.lastSyncTime, l10n.never)}',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.mutedTextColor,
                                fontSize: 12,
                              ),
                            ),
                          ),
                        ],
                      );
                // 320dp / textScale alto: badge e ultimo sync vanno a
                // capo invece di comprimersi o traboccare.
                final stack =
                    constraints.maxWidth < 420 ||
                    MediaQuery.textScalerOf(context).scale(12) > 15;
                if (stack) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _buildStatusBadge(theme, syncConfig, l10n),
                      if (lastSync != null) ...[
                        const SizedBox(height: 4),
                        lastSync,
                      ],
                    ],
                  );
                }
                return Row(
                  children: [
                    _buildStatusBadge(theme, syncConfig, l10n),
                    const SizedBox(width: 12),
                    if (lastSync != null)
                      Expanded(
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: lastSync,
                        ),
                      ),
                  ],
                );
              },
            ),

            if (cardMessage != null) ...[
              const SizedBox(height: 10),
              _buildCardMessage(theme, cardMessage),
            ],

            if (syncConfig.quotaExceeded) ...[
              const SizedBox(height: 10),
              Semantics(
                liveRegion: true,
                child: Container(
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
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: theme.colorScheme.onSurface,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        // WebDAV: testo neutro, niente account/amministratore.
                        syncConfig.isWebDav
                            ? l10n.webdavQuotaExceededMessage
                            : l10n.quotaExceededMessage,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurface,
                        ),
                      ),
                      if (_quotaLine(l10n, syncConfig) case final line?) ...[
                        const SizedBox(height: 6),
                        Text(
                          line,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.onSurface,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],

            if (ref.read(syncProvider.notifier).pendingFullResync
                case final pending?) ...[
              const SizedBox(height: 10),
              _buildFullResyncConfirmation(context, theme, l10n, pending),
            ],

            // Blocco di integrità dello stato WebDAV: azione di
            // recupero esplicita, solo da connessi (l'identità su
            // cui azzerare la base è quella attiva). Da non connessi
            // lo stesso dialog compare nel flusso di collegamento.
            if (syncConfig.isWebDav &&
                syncConfig.isAuthenticated &&
                (syncConfig.webdavConnectError?.requiresStateRecovery ??
                    false)) ...[
              const SizedBox(height: 10),
              _buildWebDavStateRecovery(context, theme, l10n, syncConfig),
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
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 220),
                              child: Text(
                                syncConfig.username ?? l10n.usernameLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleMedium,
                              ),
                            ),
                            _buildTransportChip(
                              theme,
                              syncConfig.isWebDav
                                  ? l10n.transportWebDavChip
                                  : l10n.transportBackendChip,
                            ),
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
                  crossAxisAlignment: CrossAxisAlignment.start,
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
                // Riga persistente solo se la card non sta già
                // mostrando lo stesso avviso tipizzato.
                if (ref
                        .read(secureStorageProvider)
                        .isWebDavCredentialsMemoryOnly &&
                    syncConfig.lastSyncMessageReason !=
                        SyncMessageReason.memoryOnly) ...[
                  const SizedBox(height: 6),
                  Semantics(
                    liveRegion: true,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.memory_outlined,
                          size: 15,
                          color: theme.warningColor,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            l10n.webdavMemoryOnlyNotice,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurface,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                // Quota dichiarata dal server (anche parziale):
                // mostrata senza esaurimento, mai inventata.
                if (syncConfig.quotaKnown &&
                    !syncConfig.quotaExceeded &&
                    _quotaLine(l10n, syncConfig) != null) ...[
                  const SizedBox(height: 6),
                  Semantics(
                    liveRegion: true,
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.storage_outlined,
                          size: 15,
                          color: theme.mutedTextColor,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            _quotaLine(l10n, syncConfig)!,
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
              ],
              // Avviso persistente anche a connessione già configurata,
              // sempre, secondo la matrice: LAN ambra, nome/pubblico
              // rosso, e a restrizione riattivata dopo il collegamento
              // "bloccata dall'impostazione" (la rete resta gated dal
              // core, qui si classifica solo l'avviso). WebDAV: dal
              // flag tipizzato + host, mai da serverUrl (solo backend,
              // vuoto sul WebDAV).
              if (_buildHttpWarning(
                    theme,
                    l10n,
                    kind: syncConfig.isWebDav
                        ? _httpWarningKindForHost(
                            syncConfig.webdavHost,
                            isUnencryptedHttp:
                                syncConfig.webdavIsUnencryptedHttp,
                            restrictHttpToLocalNetwork:
                                syncConfig.restrictHttpToLocalNetwork,
                          )
                        : _httpWarningKindForUrl(
                            syncConfig.serverUrl,
                            restrictHttpToLocalNetwork:
                                syncConfig.restrictHttpToLocalNetwork,
                          ),
                    webDav: syncConfig.isWebDav,
                    connected: true,
                  )
                  case final connectedWarning?) ...[
                const SizedBox(height: 12),
                connectedWarning,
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
                    onPressed: (_disconnectingWebDav || _resettingWebDavState)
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
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    TextButton(
                      onPressed: _loggingOutAll
                          ? null
                          : () => _confirmLogoutAll(context, l10n),
                      style: TextButton.styleFrom(
                        foregroundColor: theme.dangerColor.withValues(
                          alpha: 0.8,
                        ),
                        disabledForegroundColor: theme.dangerColor.withValues(
                          alpha: 0.4,
                        ),
                        minimumSize: const Size(0, 48),
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        textStyle: theme.textTheme.bodySmall?.copyWith(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      child: Text(l10n.logoutAllDevices),
                    ),
                    TextButton(
                      onPressed: _disconnectingBackend
                          ? null
                          : () => _confirmDisconnectBackend(l10n),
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
                // Il form in uscita non deve restare in albero semantico
                // né ricevere tocchi/focus durante la transizione: solo
                // il form selezionato è annunciato e interattivo.
                transitionBuilder: (child, animation) {
                  final isCurrent =
                      child.key == ValueKey<SyncTransport>(_selectedTransport);
                  return FadeTransition(
                    opacity: animation,
                    child: IgnorePointer(
                      ignoring: !isCurrent,
                      child: ExcludeSemantics(
                        excluding: !isCurrent,
                        child: child,
                      ),
                    ),
                  );
                },
                child: KeyedSubtree(
                  key: ValueKey<SyncTransport>(_selectedTransport),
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

  /// Chip sobria del trasporto attivo: sostituisce il selettore da
  /// connessi. Colori solo da tema.
  Widget _buildTransportChip(ThemeData theme, String label) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: theme.colorScheme.primaryContainer,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(
          color: theme.colorScheme.onPrimaryContainer,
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
        // Niente tapTargetSize shrinkWrap: con quello il selettore
        // rendeva 40dp nonostante minimumSize 48.
        style: SegmentedButton.styleFrom(minimumSize: const Size(0, 48)),
        onSelectionChanged: (_webDavBusy || _backendBusy)
            ? null
            : (selection) {
                setState(() {
                  _transportChosenByUser = true;
                  _selectedTransport = selection.first;
                });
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
    bool enabled = true,
  }) {
    // A busy anche i colori dicono disabilitato, non solo il tap.
    final color = enabled
        ? theme.colorScheme.primary
        : theme.colorScheme.primary.withValues(alpha: 0.38);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Una sola etichetta per lo screen reader: quella dichiarata
        // qui sul nodo pulsante/espanso. Il contenuto visivo è fuori
        // dalla semantica (ExcludeSemantics sul contenuto +
        // excludeFromSemantics sull'InkWell): senza, il Text del
        // titolo si fonderebbe con la label e verrebbe annunciato
        // due volte.
        Semantics(
          container: true,
          button: true,
          // Senza enabled TalkBack non annuncia il disabilitato a
          // busy: onTap null da solo non basta.
          enabled: enabled,
          expanded: expanded,
          label: title,
          onTap: enabled ? () => onChanged(!expanded) : null,
          child: InkWell(
            excludeFromSemantics: true,
            onTap: enabled ? () => onChanged(!expanded) : null,
            borderRadius: BorderRadius.circular(AppTheme.radiusSmall),
            child: ExcludeSemantics(
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        title,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: color,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Icon(
                      expanded
                          ? Icons.expand_less_rounded
                          : Icons.expand_more_rounded,
                      size: 20,
                      color: color,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (expanded) child,
      ],
    );
  }

  /// Form WebDAV con la stessa impostazione di quello backend (campi
  /// filled, CTA piena), ma non identico: validazione con errorText e
  /// focus, sezioni espandibili (aiuto password app, cartella
  /// avanzata), fasi sulla CTA e attesa lunga dichiarata.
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
          focusNode: _webDavUrlFocus,
          enabled: !busy,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.next,
          autofillHints: const [AutofillHints.url],
          onChanged: (_) {
            if (_webDavUrlError != null) {
              setState(() => _webDavUrlError = null);
            }
          },
          onSubmitted: (_) => _webDavUsernameFocus.requestFocus(),
          decoration: InputDecoration(
            labelText: l10n.cloudAddressLabel,
            hintText: 'https://cloud.example.com',
            helperText: _webDavUrlError == null
                ? l10n.cloudAddressHelper
                : null,
            errorText: _webDavUrlError,
            prefixIcon: const Icon(Icons.cloud_outlined, size: 20),
          ),
        ),
        // Avviso in tempo reale mentre si digita, secondo lo switch
        // sicurezza: bloccato/pubblico rosso, LAN ambra.
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: _webDavUrlController,
          builder: (context, value, child) => _buildFormUrlWarning(
            theme,
            l10n,
            text: value.text,
            restrictHttpToLocalNetwork: syncConfig.restrictHttpToLocalNetwork,
            webDav: true,
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _webDavUsernameController,
          focusNode: _webDavUsernameFocus,
          enabled: !busy,
          textInputAction: TextInputAction.next,
          textCapitalization: TextCapitalization.none,
          autofillHints: const [AutofillHints.username],
          autocorrect: false,
          enableSuggestions: false,
          onChanged: (_) {
            if (_webDavUsernameError != null) {
              setState(() => _webDavUsernameError = null);
            }
          },
          onSubmitted: (_) => _webDavPasswordFocus.requestFocus(),
          decoration: InputDecoration(
            labelText: l10n.usernameLabel,
            hintText: 'mario.rossi',
            errorText: _webDavUsernameError,
            prefixIcon: const Icon(Icons.person_outline_rounded, size: 20),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _webDavPasswordController,
          focusNode: _webDavPasswordFocus,
          enabled: !busy,
          obscureText: _obscureWebDavPassword,
          textInputAction: TextInputAction.done,
          autofillHints: const [AutofillHints.password],
          onChanged: (_) {
            if (_webDavPasswordError != null) {
              setState(() => _webDavPasswordError = null);
            }
          },
          onSubmitted: (_) {
            if (!busy) _connectWebDav(context, l10n);
          },
          decoration: InputDecoration(
            labelText: l10n.appPasswordLabel,
            errorText: _webDavPasswordError,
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
          enabled: !busy,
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
          enabled: !busy,
          onChanged: (value) => setState(() => _webDavAdvancedExpanded = value),
          child: Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: TextField(
              controller: _webDavFolderController,
              focusNode: _webDavFolderFocus,
              enabled: !busy,
              textInputAction: TextInputAction.done,
              textCapitalization: TextCapitalization.none,
              autocorrect: false,
              enableSuggestions: false,
              onChanged: (_) {
                if (_webDavFolderError != null) {
                  setState(() => _webDavFolderError = null);
                }
              },
              decoration: InputDecoration(
                labelText: l10n.webdavFolderLabel,
                hintText: 'Scripta',
                helperText: _webDavFolderError == null
                    ? l10n.webdavFolderHelper
                    : null,
                errorText: _webDavFolderError,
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
        if (busy && _webDavLongWait) ...[
          const SizedBox(height: 8),
          Semantics(
            liveRegion: true,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.hourglass_top_rounded,
                  size: 15,
                  color: theme.mutedTextColor,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    l10n.webdavConnectStillWorking,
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
      ],
    );
  }

  /// Testo errore WebDAV nella lingua dell'interfaccia: il provider
  /// espone il kind tipizzato, la UI lo mappa sulle chiavi l10n.
  String _webDavConnectErrorText(
    AppLocalizations l10n,
    WebDavConnectError error,
  ) => switch (error) {
    WebDavConnectError.manifestMissingWithFiles =>
      l10n.webdav_connect_error_manifestMissingWithFiles,
    WebDavConnectError.manifestUnreadable =>
      l10n.webdav_connect_error_manifestUnreadable,
    WebDavConnectError.vaultMismatch => l10n.webdav_connect_error_vaultMismatch,
    WebDavConnectError.confirmationRequired =>
      l10n.webdav_connect_error_confirmationRequired,
    WebDavConnectError.accountSwitchConfirmationRequired =>
      l10n.webdav_connect_error_accountSwitchConfirmationRequired,
    WebDavConnectError.localNetworkPermissionDenied =>
      l10n.webdav_connect_error_localNetworkPermissionDenied,
    WebDavConnectError.localStateUnreadable =>
      l10n.webdav_connect_error_localStateUnreadable,
    WebDavConnectError.localStateInconsistent =>
      l10n.webdav_connect_error_localStateInconsistent,
    WebDavConnectError.remoteStateRegressed =>
      l10n.webdav_connect_error_remoteStateRegressed,
    WebDavConnectError.httpBlockedBySetting =>
      l10n.webdav_connect_error_httpBlockedBySetting,
  };

  String _webDavErrorText(AppLocalizations l10n, [SyncConfig? config]) {
    final SyncConfig configState = config ?? ref.read(syncProvider);
    final connectError =
        configState.webdavConnectError ??
        ref.read(syncProvider.notifier).lastWebDavConnectError;
    if (connectError != null) {
      return _webDavConnectErrorText(l10n, connectError);
    }
    final kind =
        configState.webdavErrorKind ??
        ref.read(syncProvider.notifier).lastWebDavErrorKind;
    if (kind == null) {
      // Mai testo grezzo del provider: senza kind tipizzato resta solo
      // la chiave generica localizzata.
      return l10n.webdav_error_internal;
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

  /// Conferma prima che le credenziali lascino il dispositivo: host di
  /// destinazione, cartella e scope della password app. Con avviso
  /// http secondo la matrice: LAN ambra, nome/pubblico rosso grave
  /// con Annulla prominente e autofocus.
  Future<bool> _confirmWebDavCredentials(
    AppLocalizations l10n, {
    required String host,
    required String folder,
    required _HttpWarningKind warningKind,
  }) async {
    final theme = Theme.of(context);
    final public =
        warningKind == _HttpWarningKind.public ||
        warningKind == _HttpWarningKind.blocked;
    final warning = _buildHttpWarning(
      theme,
      l10n,
      kind: warningKind,
      webDav: true,
      liveRegion: false,
    );
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        icon: warningKind == _HttpWarningKind.none
            ? const Icon(Icons.cloud_outlined)
            : Icon(
                public ? Icons.gpp_bad_outlined : Icons.warning_amber_rounded,
                color: public
                    ? Theme.of(dialogContext).dangerColor
                    : Theme.of(dialogContext).warningColor,
              ),
        title: Text(l10n.webdavCredentialConfirmTitle),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.webdavCredentialConfirmMessage(host, folder)),
              if (warning != null) ...[const SizedBox(height: 12), warning],
            ],
          ),
        ),
        actions: public
            ? [
                FilledButton(
                  autofocus: true,
                  style: _dialogFilledButtonStyle(),
                  onPressed: () => Navigator.of(dialogContext).pop(false),
                  child: Text(l10n.cancel),
                ),
                TextButton(
                  style: _dialogTextButtonStyle(
                    foregroundColor: Theme.of(dialogContext).dangerColor,
                  ),
                  onPressed: () => Navigator.of(dialogContext).pop(true),
                  child: Text(l10n.webdavSendCredentialsAction),
                ),
              ]
            : [
                TextButton(
                  style: _dialogTextButtonStyle(),
                  onPressed: () => Navigator.of(dialogContext).pop(false),
                  child: Text(l10n.cancel),
                ),
                FilledButton(
                  style: _dialogFilledButtonStyle(),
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
  /// Avviso http secondo la matrice LAN ambra / pubblico rosso.
  Future<bool> _confirmWebDavPreview(
    AppLocalizations l10n,
    WebDavConnectPreview preview,
  ) async {
    final theme = Theme.of(context);
    Widget infoLine(String text, IconData icon) => Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 15, color: theme.mutedTextColor),
          const SizedBox(width: 6),
          Expanded(child: Text(text)),
        ],
      ),
    );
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
              // Testo onSurface (AA), gravità dall'icona ambra.
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurface,
              ),
            ),
          ),
        ],
      ),
    );
    final previewWarningKind = _httpWarningKindForHost(
      preview.host,
      isUnencryptedHttp: preview.isUnencryptedHttp,
      restrictHttpToLocalNetwork: ref
          .read(syncProvider)
          .restrictHttpToLocalNetwork,
    );
    // Pubblico/bloccato: stessa coerenza degli altri dialog gravi,
    // Annulla prominente con autofocus e conferma danger.
    final public =
        previewWarningKind == _HttpWarningKind.public ||
        previewWarningKind == _HttpWarningKind.blocked;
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
              if (!preview.remoteEmpty)
                infoLine(
                  l10n.webdavPreviewRemoteTotals(
                    preview.remoteNoteCount,
                    _formatBytes(preview.remoteNoteBytes),
                    preview.remoteAttachmentCount,
                    _formatBytes(preview.remoteAttachmentBytes),
                  ),
                  Icons.storage_outlined,
                ),
              if (!preview.folderExists)
                infoLine(
                  l10n.webdavPreviewFolderWillBeCreated(preview.folder),
                  Icons.create_new_folder_outlined,
                ),
              if (preview.manifestRecoveredFromPrev)
                warningLine(l10n.webdavPreviewManifestRecovered),
              if (preview.quotaKnown &&
                  (preview.quotaUsedBytes != null ||
                      preview.quotaAvailableBytes != null))
                infoLine(
                  preview.quotaUsedBytes != null &&
                          preview.quotaAvailableBytes != null
                      ? l10n.webdavPreviewQuota(
                          _formatBytes(preview.quotaUsedBytes!),
                          _formatBytes(preview.quotaAvailableBytes!),
                        )
                      : preview.quotaUsedBytes != null
                      ? l10n.webdavPreviewQuotaUsed(
                          _formatBytes(preview.quotaUsedBytes!),
                        )
                      : l10n.webdavPreviewQuotaAvailable(
                          _formatBytes(preview.quotaAvailableBytes!),
                        ),
                  Icons.storage_outlined,
                ),
              if (preview.manifestMissingWithFiles)
                warningLine(
                  _webDavConnectErrorText(
                    l10n,
                    WebDavConnectError.manifestMissingWithFiles,
                  ),
                )
              else if (preview.remoteHasUnknownFiles)
                warningLine(l10n.webdavPreviewUnknownFiles),
              if (preview.vaultMismatch)
                warningLine(l10n.webdavPreviewVaultMismatch),
              if (preview.requiresAccountSwitchWipe)
                warningLine(l10n.webdavPreviewAccountSwitch),
              if (preview.memoryOnlyCredentials)
                warningLine(l10n.webdavPreviewMemoryOnly),
              // Matrice http: LAN ambra, nome/pubblico rosso,
              // bloccato se la restrizione è stata riattivata dopo
              // il probe (il collegamento verrà rifiutato).
              if (_buildHttpWarning(
                    theme,
                    l10n,
                    kind: previewWarningKind,
                    webDav: true,
                    liveRegion: false,
                  )
                  case final previewWarning?) ...[
                const SizedBox(height: 12),
                previewWarning,
              ],
            ],
          ),
        ),
        actions: public
            ? [
                FilledButton(
                  autofocus: true,
                  style: _dialogFilledButtonStyle(),
                  onPressed: () => Navigator.of(dialogContext).pop(false),
                  child: Text(l10n.cancel),
                ),
                TextButton(
                  style: _dialogTextButtonStyle(
                    foregroundColor: Theme.of(dialogContext).dangerColor,
                  ),
                  onPressed: () => Navigator.of(dialogContext).pop(true),
                  child: Text(l10n.webdavConnectAction),
                ),
              ]
            : [
                TextButton(
                  style: _dialogTextButtonStyle(),
                  onPressed: () => Navigator.of(dialogContext).pop(false),
                  child: Text(l10n.cancel),
                ),
                FilledButton(
                  style: _dialogFilledButtonStyle(),
                  onPressed: () => Navigator.of(dialogContext).pop(true),
                  child: Text(l10n.webdavConnectAction),
                ),
              ],
      ),
    );
    return confirmed == true && mounted;
  }

  /// Validazione locale prima di qualsiasi dialog/rete: errorText sul
  /// campo, focus sul primo invalido, opzioni avanzate espanse se la
  /// cartella è invalida. Restituisce i valori puliti o null.
  ({String url, String username, String password, String folder})?
  _validateWebDavForm(AppLocalizations l10n) {
    final rawUrl = _webDavUrlController.text.trim();
    final username = _webDavUsernameController.text.trim();
    final password = _webDavPasswordController.text;
    final folder = _webDavFolderController.text.trim().isEmpty
        ? 'Scripta'
        : _webDavFolderController.text.trim();

    String? urlError;
    String? cleanedUrl;
    if (rawUrl.isEmpty) {
      urlError = l10n.requiredField;
    } else {
      try {
        cleanedUrl = cleanServerUrl(
          rawUrl,
          allowHttpOutsideLocalAllowlist: !ref
              .read(syncProvider)
              .restrictHttpToLocalNetwork,
        );
      } on ServerUrlException catch (e) {
        urlError = switch (e.problem) {
          ServerUrlProblem.scheme => l10n.webdavAddressInvalid,
          ServerUrlProblem.components => l10n.webdavAddressComponentsInvalid,
          ServerUrlProblem.insecure => l10n.webdavAddressInsecure,
        };
      }
    }
    var usernameError = username.isEmpty
        ? l10n.requiredField
        : (username == '.' ||
                  username == '..' ||
                  username.contains('/') ||
                  username.contains(r'\') ||
                  username.runes.any((r) => r < 0x20 || r == 0x7f)
              ? l10n.webdavUsernameInvalid
              : null);
    final passwordError = password.trim().isEmpty ? l10n.requiredField : null;
    var folderError = isValidWebDavFolderName(folder)
        ? null
        : l10n.webdavFolderInvalid;
    // Cartella EFFETTIVA e username nel path DAV preciso, validati
    // prima di qualsiasi dialog: un path .../files/<altro>/... o una
    // cartella effettiva invalida non devono arrivare alla conferma
    // credenziali né al provider.
    if (cleanedUrl != null) {
      // Solo la cartella del path DAV preciso è effettiva certa: un
      // ultimo segmento generico invalido non blocca (gli altri
      // candidati restano validi e il provider riverifica il target).
      final precise = _preciseDavFolder(cleanedUrl);
      if (precise != null && !isValidWebDavFolderName(precise)) {
        folderError ??= l10n.webdavFolderInvalid;
      }
      final segments = Uri.parse(cleanedUrl).pathSegments
          .where((e) => e.isNotEmpty)
          .toList();
      for (var i = 0; i + 3 < segments.length; i++) {
        if (segments[i] == 'remote.php' &&
            segments[i + 1] == 'dav' &&
            segments[i + 2] == 'files') {
          if (segments[i + 3] != username) {
            usernameError ??= l10n.webdavUsernameInvalid;
          }
          break;
        }
      }
    }

    setState(() {
      _webDavUrlError = urlError;
      _webDavUsernameError = usernameError;
      _webDavPasswordError = passwordError;
      _webDavFolderError = folderError;
      if (folderError != null) _webDavAdvancedExpanded = true;
    });

    final firstInvalid = urlError != null
        ? _webDavUrlFocus
        : usernameError != null
        ? _webDavUsernameFocus
        : passwordError != null
        ? _webDavPasswordFocus
        : folderError != null
        ? _webDavFolderFocus
        : null;
    if (firstInvalid != null) {
      // Post-frame: se la cartella era collassata, il campo deve prima
      // esistere per ricevere focus ed essere portato in vista.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        firstInvalid.requestFocus();
        final focusContext = firstInvalid.context;
        if (focusContext != null) {
          Scrollable.ensureVisible(
            focusContext,
            alignment: 0.2,
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : const Duration(milliseconds: 200),
          );
        }
      });
      return null;
    }
    return (
      url: cleanedUrl!,
      username: username,
      password: password,
      folder: folder,
    );
  }

  /// Flusso unico "Collega e sincronizza": validazione locale →
  /// conferma destinazione/scope prima dell'invio credenziali →
  /// anteprima con conteggi → collegamento. In caso di errore i campi
  /// restano compilati.
  Future<void> _connectWebDav(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    // Niente doppi tap: un secondo flusso concorrente mostrerebbe
    // dialog sovrapposti e due collegamenti in gara.
    if (_webDavBusy || _backendBusy) return;
    final validated = _validateWebDavForm(l10n);
    if (validated == null) return;
    final url = validated.url;
    final username = validated.username;
    final password = validated.password;
    final folder = validated.folder;

    final confirmedSend = await _confirmWebDavCredentials(
      l10n,
      // Destinazione esatta senza path: scheme://host[:porta] e
      // cartella effettiva (dal path DAV preciso, se presente).
      host: _originForDisplay(url),
      folder: _effectiveFolderForDisplay(url, folder),
      warningKind: _httpWarningKindForUrl(
        url,
        restrictHttpToLocalNetwork: ref
            .read(syncProvider)
            .restrictHttpToLocalNetwork,
      ),
    );
    if (!confirmedSend || !context.mounted) return;

    setState(() {
      _webDavBusy = true;
      _webDavPhase = _WebDavPhase.checking;
      _webDavLongWait = false;
    });
    // L'API provider non espone cancellazione: dopo un'attesa lunga lo
    // si dichiara in chiaro invece di offrire un annulla finto. Il
    // timer si sospende durante i dialog di conferma.
    _webDavWaitRemaining = const Duration(seconds: 15);
    _startWebDavWaitTimer();
    var cancelledByUser = false;
    var success = false;
    try {
      // Un solo flusso provider: risoluzione e anteprima interne, il
      // dialog con i conteggi è la callback confirmPreview; la fase
      // passa a "sincronizzazione" solo dopo la conferma.
      success = await ref
          .read(syncProvider.notifier)
          .connectWebDav(
            url: url,
            username: username,
            password: password,
            folder: folder,
            confirmPreview: (preview) async {
              _suspendWebDavWaitTimer();
              final confirmed = await _confirmWebDavPreview(l10n, preview);
              _resumeWebDavWaitTimer();
              cancelledByUser = !confirmed;
              if (confirmed && mounted) {
                setState(() => _webDavPhase = _WebDavPhase.syncing);
              }
              return confirmed;
            },
            confirmAccountSwitch: (info) async {
              _suspendWebDavWaitTimer();
              final confirmed = await _confirmAccountSwitchWipe(l10n, info);
              _resumeWebDavWaitTimer();
              cancelledByUser = !confirmed;
              return confirmed;
            },
            // Stato locale bloccato scoperto in anteprima: stesso
            // dialog di recupero della card; annullare non tocca
            // nulla e chiude il collegamento.
            confirmStateRecovery: (error) async {
              _suspendWebDavWaitTimer();
              final confirmed = await _confirmWebDavStateRecovery(l10n);
              _resumeWebDavWaitTimer();
              cancelledByUser = !confirmed;
              return confirmed;
            },
          );
    } catch (_) {
      // Il provider traduce gli errori attesi in esito false; qui
      // finisce solo l'inatteso: campi conservati, messaggio
      // tipizzato/generico sotto, busy rilasciato nel finally.
      success = false;
    } finally {
      _webDavWaitTimer?.cancel();
      if (mounted) {
        setState(() {
          _webDavBusy = false;
          _webDavPhase = null;
          _webDavLongWait = false;
        });
      }
    }
    if (!mounted || !context.mounted) return;

    if (success) {
      TextInput.finishAutofillContext();
      _webDavPasswordController.clear();
      final config = ref.read(syncProvider);
      final syncOk = config.lastSyncMessageKind == SyncMessageKind.success;
      final detail = _cardMessage(l10n, config)?.text;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            syncOk
                ? l10n.webdavConnectedSuccess
                : '${l10n.loginSuccess}: ${detail ?? l10n.syncFailed}',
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

  /// Disconnetti WebDAV: dialog danger che dichiara la semantica (note
  /// intatte ovunque, si dimenticano solo le credenziali), poi si resta
  /// sul form WebDAV da non connessi.
  Future<void> _confirmDisconnectWebDav(AppLocalizations l10n) async {
    if (_disconnectingWebDav || _resettingWebDavState) return;
    final theme = Theme.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.webdavDisconnectTitle),
        content: Text(l10n.webdavDisconnectMessage),
        actions: [
          TextButton(
            style: _dialogTextButtonStyle(),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            style: _dialogFilledButtonStyle(
              backgroundColor: theme.dangerColor,
              foregroundColor: theme.colorScheme.onError,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.disconnect),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _disconnectingWebDav = true);
    var disconnected = false;
    try {
      disconnected = await ref.read(syncProvider.notifier).disconnectWebDav();
    } catch (_) {
      disconnected = false;
    } finally {
      // Busy sempre rilasciato, anche se la rimozione credenziali
      // fallisce: mai un pulsante appeso in stato disconnessione.
      if (mounted) setState(() => _disconnectingWebDav = false);
    }
    if (!mounted) return;
    if (!disconnected) {
      // Sessione ancora attiva: snackbar con retry, form invariato.
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.webdavDisconnectFailed),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    setState(() {
      _transportChosenByUser = true;
      _selectedTransport = SyncTransport.webdav;
    });
  }

  /// Disconnetti backend: conferma danger con testi propri (diversi
  /// da quelli WebDAV), niente logout immediato al tocco.
  Future<void> _confirmDisconnectBackend(AppLocalizations l10n) async {
    if (_disconnectingBackend) return;
    final theme = Theme.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(l10n.backendDisconnectTitle),
        content: Text(l10n.backendDisconnectMessage),
        actions: [
          TextButton(
            style: _dialogTextButtonStyle(),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            style: _dialogFilledButtonStyle(
              backgroundColor: theme.dangerColor,
              foregroundColor: theme.colorScheme.onError,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l10n.disconnect),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _disconnectingBackend = true);
    var disconnected = false;
    try {
      await ref.read(syncProvider.notifier).logout();
      disconnected = true;
    } catch (_) {
      disconnected = false;
    } finally {
      // Busy sempre rilasciato, anche su eccezione.
      if (mounted) setState(() => _disconnectingBackend = false);
    }
    if (!mounted) return;
    if (!disconnected) {
      // Stato/form invariati: l'utente può riprovare.
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.syncFailed),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    setState(() {
      _transportChosenByUser = true;
      _selectedTransport = SyncTransport.backend;
    });
  }

  /// Login backend con busy allineato al collegamento WebDAV:
  /// niente doppi tap, campi/selettore/occhio disabilitati durante
  /// il login, busy rilasciato nel finally anche su eccezione.
  Future<void> _loginBackend(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    if (_backendBusy || _webDavBusy) return;
    final serverUrl = _serverUrlController.text.trim();
    final username = _usernameController.text.trim();
    final password = _passwordController.text;

    if (serverUrl.isEmpty || username.isEmpty || password.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l10n.fillRequiredFields),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    // http non cifrato: conferma esplicita prima di inviare le
    // credenziali in chiaro, ambra LAN o rossa nome/pubblico secondo
    // la matrice. Solo se l'URL è altrimenti valido, così un URL
    // sbagliato (o bloccato dall'impostazione) mostra subito il suo
    // errore dal provider.
    var warningKind = _HttpWarningKind.none;
    final restrictHttpToLocalNetwork = ref
        .read(syncProvider)
        .restrictHttpToLocalNetwork;
    try {
      warningKind = _httpWarningKindForUrl(
        cleanServerUrl(
          serverUrl,
          allowHttpOutsideLocalAllowlist: !restrictHttpToLocalNetwork,
        ),
        restrictHttpToLocalNetwork: restrictHttpToLocalNetwork,
      );
    } on ServerUrlException {
      warningKind = _HttpWarningKind.none;
    }
    if ((warningKind == _HttpWarningKind.lan ||
            warningKind == _HttpWarningKind.public) &&
        !await _confirmUnencryptedHttpConnection(
          l10n,
          public: warningKind == _HttpWarningKind.public,
        )) {
      return;
    }
    if (!context.mounted || _backendBusy) return;

    setState(() => _backendBusy = true);
    var cancelledByUser = false;
    var success = false;
    try {
      success = await ref
          .read(syncProvider.notifier)
          .login(
            serverUrl: serverUrl,
            username: username,
            password: password,
            // DATA-01: senza conferma esplicita il provider annulla
            // il login e conserva dati e sessione precedente.
            confirmAccountSwitch: (info) async {
              final confirmed = await _confirmAccountSwitchWipe(l10n, info);
              cancelledByUser = !confirmed;
              return confirmed;
            },
          );
    } catch (_) {
      // Il provider traduce gli errori attesi in esito false; qui
      // finisce solo l'inatteso: campi conservati, busy rilasciato
      // nel finally, messaggio generico sotto.
      success = false;
    } finally {
      if (mounted) setState(() => _backendBusy = false);
    }
    if (!context.mounted) return;
    if (success) {
      TextInput.finishAutofillContext();
      _passwordController.clear();
      // UX-05: «sincronizzazione completata» solo se la sync
      // iniziale è davvero riuscita; se è fallita o sospesa,
      // accesso riuscito + motivo.
      final config = ref.read(syncProvider);
      final syncOk = config.lastSyncMessageKind == SyncMessageKind.success;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            syncOk
                ? l10n.syncSuccess
                : '${l10n.loginSuccess}: '
                      '${_cardMessage(l10n, config)?.text ?? l10n.syncFailed}',
          ),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } else {
      final detail = _cardMessage(l10n, ref.read(syncProvider))?.text;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            cancelledByUser
                ? l10n.loginCancelledLocalDataKept
                : detail ?? l10n.syncFailed,
          ),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  /// Form backend: stessi campi di sempre, con busy allineato a
  /// quello WebDAV (campi, occhio password e selettore disabilitati
  /// durante il login, niente doppi tap).
  Widget _buildBackendForm(
    BuildContext context,
    ThemeData theme,
    SyncConfig syncConfig,
    AppLocalizations l10n,
  ) {
    final busy = _backendBusy || syncConfig.isSyncing;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: _serverUrlController,
          enabled: !busy,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.next,
          autofillHints: const [AutofillHints.url],
          decoration: InputDecoration(
            labelText: l10n.serverUrlLabel,
            hintText: AppConstants.serverUrlPlaceholder,
            prefixIcon: const Icon(Icons.dns_outlined, size: 20),
          ),
        ),
        // Avviso in tempo reale mentre si digita l'URL, secondo lo
        // switch sicurezza: bloccato/pubblico rosso, LAN ambra; mai
        // per https o loopback.
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: _serverUrlController,
          builder: (context, value, child) => _buildFormUrlWarning(
            theme,
            l10n,
            text: value.text,
            restrictHttpToLocalNetwork: syncConfig.restrictHttpToLocalNetwork,
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _usernameController,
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
          controller: _passwordController,
          enabled: !busy,
          obscureText: _obscurePassword,
          textInputAction: TextInputAction.done,
          autofillHints: const [AutofillHints.password],
          onSubmitted: (_) {
            if (!busy) _loginBackend(context, l10n);
          },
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
              onPressed: busy
                  ? null
                  : () {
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
            icon: busy
                ? SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: theme.colorScheme.onPrimary,
                    ),
                  )
                : const Icon(Icons.login_rounded, size: 18),
            label: Text(busy ? l10n.syncing : l10n.connectLogin),
            onPressed: busy ? null : () => _loginBackend(context, l10n),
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
    final text = Semantics(
      liveRegion: true,
      child: Text(
        statusText,
        style: theme.textTheme.labelMedium?.copyWith(
          color: (isOnline || !isConnected) && !isSyncing
              ? theme.mutedTextColor
              : badgeColor,
        ),
      ),
    );
    // A 320dp/textScale alto il testo va a capo invece di traboccare
    // (FR "Non connecté" a 2.0): Flexible solo con larghezza finita,
    // nella riga larga il badge resta a misura naturale.
    return LayoutBuilder(
      builder: (context, constraints) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: badgeColor,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 7),
          if (constraints.maxWidth.isFinite) Flexible(child: text) else text,
        ],
      ),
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
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final texts = Column(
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
                  );
                  final button = FilledButton.tonalIcon(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(0, 48),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    icon: syncConfig.isSyncing
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.sync_rounded, size: 16),
                    label: Text(l10n.syncNow),
                    onPressed:
                        (syncConfig.isAuthenticated &&
                            !syncConfig.isSyncing &&
                            !_resettingWebDavState &&
                            !_acceptingFullResync)
                        ? () async {
                            final success = await notifier.triggerSync();
                            if (context.mounted) {
                              final detail = success
                                  ? null
                                  : _cardMessage(
                                      l10n,
                                      ref.read(syncProvider),
                                    )?.text;
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    success
                                        ? l10n.syncSuccess
                                        : detail ?? l10n.syncFailed,
                                  ),
                                  behavior: SnackBarBehavior.floating,
                                ),
                              );
                            }
                          }
                        : null,
                  );
                  // 320dp / textScale alto: pulsante sotto i testi, a
                  // tutta larghezza, invece di schiacciare la riga.
                  final stack =
                      constraints.maxWidth < 420 ||
                      MediaQuery.textScalerOf(context).scale(14) > 17.5;
                  if (stack) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [texts, const SizedBox(height: 8), button],
                    );
                  }
                  return Row(
                    children: [
                      Expanded(child: texts),
                      const SizedBox(width: 12),
                      button,
                    ],
                  );
                },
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
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 12,
                      runSpacing: 6,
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
              // Durante il reset il toggle è congelato (guardia anche
              // nel provider): spegnerlo a metà escluderebbe
              // l'ordering dal giro che deve pubblicare il blob vuoto.
              onChanged: syncConfig.isAuthenticated && !_resettingOrdering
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
                      minimumSize: const Size(0, 48),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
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

/// Contenitore del dialog di disattivazione: possiede countdown,
/// timer e [ValueNotifier] e li smaltisce nel [State.dispose],
/// cioè quando il dialog esce davvero dall'albero (dopo
/// l'animazione di uscita). Il countdown parte dopo il primo frame
/// del dialog visibile: i 5 secondi sono pieni di lettura, e
/// chiudere/riaprire lo fa ripartire da capo.
class _CountdownDialog extends StatefulWidget {
  const _CountdownDialog({required this.builder});

  final Widget Function(BuildContext context, ValueNotifier<int> secondsLeft)
  builder;

  @override
  State<_CountdownDialog> createState() => _CountdownDialogState();
}

class _CountdownDialogState extends State<_CountdownDialog> {
  final ValueNotifier<int> _secondsLeft = ValueNotifier<int>(5);
  Timer? _countdown;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _countdown = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (_secondsLeft.value > 0) _secondsLeft.value--;
        if (_secondsLeft.value == 0) timer.cancel();
      });
    });
  }

  @override
  void dispose() {
    _countdown?.cancel();
    _secondsLeft.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _secondsLeft);
}
