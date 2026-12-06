import 'dart:async';
import 'dart:convert';
import 'package:flutter/widgets.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';
import '../services/background.dart';
import '../services/iwof_api.dart';
import '../services/local_store.dart';
import '../services/location_service.dart';
import '../services/notifications.dart';
import '../services/remote_push.dart';
import '../services/plus_api.dart';
import '../services/session_policy.dart';
import 'models.dart';

class AppController extends ChangeNotifier with WidgetsBindingObserver {
  late final api = IwofApi(
    onSessionExpired: _markSessionExpired,
    sessionRequiresSignIn: (requested) => token == requested && _sessionExpired,
  );
  final store = LocalStore();
  final gps = LocationService();
  final notifications = JobNotifications();
  final push = RemotePush();
  final guard = RegionGuard();
  SharedPreferences? prefs;
  StreamSubscription<Position>? _location;
  Timer? _timer;
  String? token, region, error, pendingJobId;
  String search = '', selectedRole = '';
  List<Job> jobs = [], saved = [];
  List<String> cities = [], regions = [];
  List<Map<String, Object?>> alerts = [];
  bool initialized = false, busy = false, loadingMore = false, automatic = true;
  bool alertsEnabled = false, backgroundLocation = false;
  int total = 0, page = 1;
  bool get remoteActive => prefs?.getBool('remoteActive') == true;
  bool get hasSession => token != null;
  bool _sessionExpired = false;
  bool get sessionNeedsSignIn {
    final current = token;
    return current != null && (_sessionExpired || sessionHasExpired(current));
  }
  bool get canQuery => hasSession && !sessionNeedsSignIn;

  void _markSessionExpired(String requested) {
    if (token != requested || _sessionExpired) return;
    _sessionExpired = true;
    unawaited(_location?.cancel());
    _location = null;
    notifyListeners();
  }

  // Only protects local account data during reconnect. Authentication and
  // authorization still come exclusively from a successful iWof login.
  static String? _accountHint(String value) {
    final worker = PlusApi.workerIdFromSession(value);
    if (worker != null) return worker;
    final claims = sessionClaims(value);
    final id = claims?['id'] ?? claims?['sub'];
    return id is String && id.isNotEmpty ? id : id is int ? '$id' : null;
  }
  List<Job> get visibleJobs => jobs
      .where(
        (job) =>
            (selectedRole.isEmpty || job.title == selectedRole) &&
            '${job.title} ${job.store}'.toLowerCase().contains(
              search.toLowerCase(),
            ),
      )
      .toList();
  List<String> get roles => jobs.map((j) => j.title).toSet().toList()..sort();
  int get unread => alerts.where((e) => e['read'] == 0).length;

  Future<void> initialize() async {
    WidgetsBinding.instance.addObserver(this);
    prefs = await SharedPreferences.getInstance();
    token = await secureStorage.read(key: 'session');
    regions = await store.regions();
    region = regions.isEmpty ? null : regions.first;
    automatic = prefs!.getBool('automaticRegion') ?? true;
    alertsEnabled = prefs!.getBool('alertsEnabled') ?? false;
    backgroundLocation = prefs!.getBool('backgroundLocation') ?? false;
    await notifications.initialize(onTap: openJob);
    try {
      await push.initialize(
        onTap: openJob,
        onMessage: () {
          unawaited(loadLocal());
        },
      );
    } catch (_) {
      await prefs!.setBool('remoteActive', false);
    }
    final payload = await notifications.launchPayload();
    if (payload != null) openJob(payload);
    await loadLocal();
    initialized = true;
    notifyListeners();
    if (canQuery) {
      await loadCities();
      if (automatic) await locate(prompt: false);
      if (region != null) await refresh();
      await startLocationStream();
      if (alertsEnabled) await enableBackground();
    }
    _timer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (canQuery && automatic && (_foreground || backgroundLocation)) {
        unawaited(confirmLocation());
      }
      if (canQuery && alertsEnabled && !busy && _foreground) {
        unawaited(checkNew());
      }
    });
  }

  void openJob(String id) {
    pendingJobId = id;
    notifyListeners();
  }

  void consumeJob() {
    pendingJobId = null;
  }

  Future<void> login(String phone, String password) async {
    if (busy) return;
    final prior = token;
    final reconnecting = sessionNeedsSignIn;
    busy = true;
    error = null;
    notifyListeners();
    try {
      final issued = await api.login(phone, password);
      if (sessionHasExpired(issued)) {
        throw const FormatException('O iWof retornou uma sessão já expirada. Tente mais tarde.');
      }
      if (reconnecting && prior != null && prior != issued) {
        final previousAccount = _accountHint(prior);
        if (previousAccount == null || previousAccount != _accountHint(issued)) {
          throw const FormatException('Não foi possível confirmar que é a mesma conta. Para trocar de conta, use Sair no Perfil antes de entrar.');
        }
      }
      if (token != prior) return;
      await secureStorage.write(key: 'session', value: issued);
      token = issued;
      _sessionExpired = false;
      await loadCities();
    } catch (e) {
      error = cleanError(e);
      rethrow;
    } finally {
      busy = false;
      notifyListeners();
    }
    if (!canQuery) return;
    if (reconnecting) {
      // Keep the selected region, saved jobs and alerts.
      unawaited(_restoreAfterReconnect());
      return;
    }
    if (automatic) await locate(prompt: true);
    if (region != null) await refresh();
    await startLocationStream();
  }

  Future<void> _restoreAfterReconnect() async {
    try {
      await refresh();
      if (!canQuery) return;
      await startLocationStream();
      if (alertsEnabled) {
        await enableBackground();
        await checkNew();
      }
    } catch (e) {
      error = cleanError(e);
      notifyListeners();
    }
  }

  Future<void> logout({bool unregisterRemote = true}) async {
    // Ordinary logout requires server cleanup; account deletion always clears local data.
    if (unregisterRemote) {
      await push.unregister();
    } else {
      try {
        await push.unregister();
      } catch (_) {
        /* The account was deleted; do not retain its local session. */
      }
    }
    token = null;
    _sessionExpired = false;
    await _location?.cancel();
    _location = null;
    await Workmanager().cancelByUniqueName(monitorTask);
    await secureStorage.delete(key: 'session');
    await store.clearAccount();
    await notifications.plugin.cancelAll();
    await prefs!.setBool('remoteActive', false);
    await prefs!.setBool('alertsEnabled', false);
    alertsEnabled = false;
    jobs = [];
    saved = [];
    alerts = [];
    region = null;
    regions = [];
    total = 0;
    error = null;
    notifyListeners();
  }

  Future<void> loadCities() async {
    if (!canQuery) return;
    try {
      cities = await api.cities(token!);
    } catch (e) {
      error = cleanError(e);
    }
    notifyListeners();
  }

  Future<void> loadLocal() async {
    saved = await store.saved();
    alerts = await store.alerts();
    notifyListeners();
  }

  Future<void> chooseRegion(String city, {bool manual = true}) => chooseRegions([city], manual: manual);

  Future<void> chooseRegions(List<String> selected, {bool manual = true}) async {
    if (selected.isEmpty) return;
    _regionRevision++;
    if (manual) {
      automatic = false;
      await prefs!.setBool('automaticRegion', false);
      await _location?.cancel();
      _location = null;
    }
    regions = selected.map((city) => city.trim()).where((city) => city.isNotEmpty).toSet().toList();
    if (regions.isEmpty) return;
    region = regions.first;
    selectedRole = '';
    jobs = [];
    total = 0;
    page = 1;
    await store.setRegions(regions);
    await push.sync();
    notifyListeners();
    await refresh();
    if (!prefs!.containsKey('alertsEnabled')) {
      await prefs!.setBool('alertsEnabled', false);
      try {
        await setAlerts(true);
      } catch (e) {
        error = cleanError(e);
        notifyListeners();
      }
    } else if (alertsEnabled) {
      await checkNew();
    }
  }

  Future<void> locate({required bool prompt}) async {
    final revision = _regionRevision;
    try {
      if (prompt) {
        if (!await gps.ensurePermission()) {
          throw Exception('Permita a localização ou escolha uma cidade.');
        }
      } else {
        final permission = await Geolocator.checkPermission();
        if (permission != LocationPermission.whileInUse &&
            permission != LocationPermission.always) {
          return;
        }
        if (!await Geolocator.isLocationServiceEnabled()) return;
      }
      final position = await gps.current();
      final city = await gps.city(position);
      if (revision != _regionRevision || !canQuery) return;
      if (!prompt &&
          region != null &&
          normalizeCity(region!) != normalizeCity(city)) {
        final accepted = guard.accept(
          region!,
          city,
          position.accuracy,
          DateTime.now(),
        );
        if (accepted == null) return;
      }
      automatic = true;
      await prefs!.setBool('automaticRegion', true);
      await chooseRegion(city, manual: false);
      await startLocationStream();
    } catch (e) {
      error = cleanError(e);
      notifyListeners();
    }
  }

  bool _resolvingLocation = false;
  int _regionRevision = 0;
  Future<void> startLocationStream() async {
    await _location?.cancel();
    _location = null;
    if (!automatic || !canQuery) return;
    final permission = await Geolocator.checkPermission();
    if (permission != LocationPermission.whileInUse &&
        permission != LocationPermission.always) {
      return;
    }
    _location = gps
        .stream(background: backgroundLocation)
        .listen(
          (position) {
            unawaited(observePosition(position));
          },
          onError: (_) {
            error =
                'Não foi possível acompanhar o GPS. A última região foi mantida.';
            notifyListeners();
          },
        );
  }

  Future<void> confirmLocation() async {
    if (!automatic || !canQuery || _resolvingLocation) return;
    try {
      await observePosition(await gps.current());
    } catch (_) {
      /* Keep region. */
    }
  }

  Future<void> observePosition(Position position) async {
    if (_resolvingLocation || !automatic || !canQuery) return;
    _resolvingLocation = true;
    final revision = _regionRevision;
    try {
      final next = await gps.city(position);
      if (!automatic || !canQuery || revision != _regionRevision) return;
      final accepted = guard.accept(
        region ?? '',
        next,
        position.accuracy,
        DateTime.now(),
      );
      if (accepted != null) await chooseRegion(accepted, manual: false);
    } catch (_) {
      /* Keep last known region. */
    } finally {
      _resolvingLocation = false;
    }
  }

  Future<void> setBackgroundLocation(bool enabled) async {
    if (enabled) {
      if (!await gps.ensurePermission()) {
        throw Exception('Permita a localização primeiro.');
      }
      if (await Geolocator.checkPermission() != LocationPermission.always) {
        await Geolocator.openAppSettings();
        throw Exception(
          'Nas permissões do Android, escolha localização “Permitir o tempo todo” e ative esta opção novamente.',
        );
      }
    }
    backgroundLocation = enabled;
    await prefs!.setBool('backgroundLocation', enabled);
    await startLocationStream();
    notifyListeners();
  }

  Future<void> setAlerts(bool enabled) async {
    if (enabled && region == null) {
      throw Exception('Escolha uma região antes de ativar os avisos.');
    }
    if (enabled && !await notifications.permission()) {
      throw Exception('Permita as notificações nas configurações do Android.');
    }
    alertsEnabled = enabled;
    await prefs!.setBool('alertsEnabled', enabled);
    if (enabled) {
      await checkNew();
      await enableBackground();
    } else {
      await Workmanager().cancelByUniqueName(monitorTask);
      await notifications.plugin.cancelAll();
    }
    await push.sync();
    notifyListeners();
  }

  Future<void> refresh() async {
    if (!canQuery || region == null || busy) return;
    final requestedRevision = _regionRevision;
    final requestedToken = token!;
    final selected = List<String>.from(regions);
    busy = true;
    error = null;
    notifyListeners();
    try {
      if (selected.length <= 1) {
        final result = await api.jobs(requestedToken, region!, 1);
        if (requestedRevision != _regionRevision || token != requestedToken) return;
        jobs = result.jobs;
        total = result.total;
      } else {
        final result = await Future.wait(selected.map((city) => api.allJobs(requestedToken, city)));
        if (requestedRevision != _regionRevision || token != requestedToken) return;
        final byId = <String, Job>{};
        for (final cityJobs in result) {
          for (final job in cityJobs) { byId[job.id] = job; }
        }
        jobs = byId.values.toList();
        total = jobs.length;
      }
      page = 1;
    } catch (e) {
      if (requestedRevision == _regionRevision && token == requestedToken) error = cleanError(e);
    } finally {
      busy = false;
      notifyListeners();
      if (requestedRevision != _regionRevision && token != null) unawaited(refresh());
    }
  }

  Future<void> loadMore() async {
    if (loadingMore ||
        busy ||
        jobs.length >= total ||
        !canQuery ||
        region == null) {
      return;
    }
    final city = region!, session = token!;
    loadingMore = true;
    notifyListeners();
    try {
      final result = await api.jobs(session, city, page + 1);
      if (city != region || token != session) return;
      final byId = {for (final job in jobs) job.id: job};
      for (final job in result.jobs) {
        byId[job.id] = job;
      }
      if (byId.length == jobs.length && jobs.length < result.total) {
        throw Exception(
          'Não foi possível avançar a paginação. Atualize a lista.',
        );
      }
      jobs = byId.values.toList();
      page++;
      total = result.total;
    } catch (e) {
      error = cleanError(e);
    } finally {
      loadingMore = false;
      notifyListeners();
    }
  }

  bool _checking = false;
  bool _foreground = true;
  Future<void> checkNew() async {
    if (_checking || !alertsEnabled || !canQuery || region == null) return;
    _checking = true;
    final selected = List<String>.from(regions);
    final session = token!;
    final selectedRevision = _regionRevision;
    try {
      await push.sync();
      if (!remoteActive) {
        final revision = await store.regionVersion();
        for (final city in selected) {
          final result = await api.allJobs(session, city);
          if (!alertsEnabled || token != session || selectedRevision != _regionRevision) return;
          await store.recordSnapshot(city, result, revision: revision);
        }
        await notifications.flush(store);
      }
      await prefs!.setString('lastCheck', DateTime.now().toIso8601String());
      await loadLocal();
    } catch (e) {
      error = cleanError(e);
      notifyListeners();
    } finally {
      _checking = false;
    }
  }

  Future<void> toggleSaved(Job job) async {
    await store.toggleSaved(job);
    await loadLocal();
  }

  Future<void> markAllAlertsRead() async {
    await store.markAllAlertsRead();
    await loadLocal();
  }

  Future<void> deleteAllAlerts() async {
    await store.deleteAllAlerts();
    await loadLocal();
  }

  Future<void> readAlert(Map<String, Object?> alert) async {
    await store.markRead(alert['id'] as int);
    await loadLocal();
    openJob('${alert['job_id']}');
  }

  String alertRegion(Map<String, Object?> alert) =>
      '${jsonDecode(alert['body'] as String)['region_label'] ?? alert['city']}';
  Job alertJob(Map<String, Object?> alert) =>
      Job.fromJson(jsonDecode(alert['body'] as String));
  static String cleanError(Object e) => e.toString().replaceFirst(
    RegExp(r'^(Exception|FormatException):\s*'),
    '',
  );
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (state == AppLifecycleState.resumed && canQuery) {
      unawaited(_resume());
    } else if (state == AppLifecycleState.paused && !backgroundLocation) {
      unawaited(_location?.cancel());
      _location = null;
    }
  }

  Future<void> _resume() async {
    await prefs!.reload();
    regions = await store.regions();
    region = regions.isEmpty ? null : regions.first;
    await loadLocal();
    if (automatic) await locate(prompt: false);
    await startLocationStream();
    await checkNew();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    unawaited(_location?.cancel());
    super.dispose();
  }
}

