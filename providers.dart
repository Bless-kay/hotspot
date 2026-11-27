import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';

import 'auth/auth_repository.dart';
import 'auth/firebase_user_repository.dart';
import 'auth/local_user_repository.dart';
import 'core/geo.dart';
import 'core/recommend.dart';
import 'data/directions_service.dart';
import 'data/firestore_user_data.dart';
import 'data/hotspot_repository.dart';
import 'data/mock_places_repository.dart';
import 'data/mock_repository.dart';
import 'data/osm_places_repository.dart';
import 'data/places_repository.dart';
import 'data/preferences_repository.dart';
import 'data/push_messaging.dart';
import 'data/saved_places_repository.dart';
import 'models/live_event.dart';
import 'models/place.dart';
import 'models/preferences.dart';
import 'models/user.dart';
import 'models/venue.dart';

// ------------------------------------------------------------- backend

/// Overrides that keep accounts, saved places and preferences on the device
/// instead of Firebase: used in tests and when Firebase cannot start (e.g.
/// on Linux desktop, which Firebase does not support).
final List<Override> localBackendOverrides = [
  authRepositoryProvider.overrideWithValue(LocalUserRepository()),
  savedPlacesRepositoryProvider.overrideWithValue(
    LocalSavedPlacesRepository(),
  ),
  preferencesRepositoryProvider.overrideWithValue(
    LocalPreferencesRepository(),
  ),
  pushMessagingProvider.overrideWithValue(const NoPushMessaging()),
];

// ---------------------------------------------------------------- data

/// Swap MockRepository for a SupabaseRepository here when the backend exists.
final repositoryProvider =
    Provider<HotspotRepository>((ref) => MockRepository());

final eventsProvider = FutureProvider<List<LiveEvent>>(
  (ref) => ref.watch(repositoryProvider).fetchEvents(),
);

final venuesProvider = FutureProvider<List<Venue>>(
  (ref) => ref.watch(repositoryProvider).fetchVenues(),
);

// ------------------------------------------------------------- accounts

/// Firebase Authentication (see [localBackendOverrides] for the on-device
/// fallback).
final authRepositoryProvider = Provider<AuthRepository>(
  (ref) => FirebaseUserRepository(),
);

/// The signed-in account, or null when nobody has signed in.
final currentUserProvider = FutureProvider<User?>((ref) async {
  return ref.read(authRepositoryProvider).currentUser();
});

// ---------------------------------------------------------------- places

final placesRepositoryProvider = Provider<PlacesRepository>(
  (ref) => OsmPlacesRepository(),
);

/// Centre of the searches: the user's position, or the default centre when
/// the location is off. Rounded to ~1 km so walking around does not refetch
/// the places on every location update.
final searchCenterProvider = Provider<LatLng>((ref) {
  final user = ref.watch(userLatLngProvider);
  if (user == null) return defaultCenter;
  double round(double v) => (v * 100).roundToDouble() / 100;
  return LatLng(round(user.latitude), round(user.longitude));
});

/// Search radius in metres, from the user's preferences.
final searchRadiusMetersProvider = Provider<double>((ref) {
  final km = ref.watch(
    preferencesProvider.select((p) => p.valueOrNull?.radiusKm),
  );
  return (km ?? UserPreferences.defaultRadiusKm) * 1000;
});

/// Study spaces, event venues, hotels and lodges near the user (or the
/// default centre when the location is off). Online data first; the offline
/// sample data when the online request fails or finds nothing.
final recommendedPlacesProvider = FutureProvider<List<Place>>((ref) async {
  final center = ref.watch(searchCenterProvider);
  final radius = ref.watch(searchRadiusMetersProvider);
  try {
    final places = await ref
        .read(placesRepositoryProvider)
        .fetchRecommendedPlaces(center: center, radiusMeters: radius);
    if (places.isNotEmpty) return places;
  } catch (_) {
    // Fall through to the offline sample places.
  }
  return MockPlacesRepository()
      .fetchRecommendedPlaces(center: center, radiusMeters: radius);
});

/// Category selected on the Explore screen; null means all categories.
final exploreCategoryProvider = StateProvider<PlaceCategory?>((ref) => null);

/// Places of the selected Explore category, best recommendation first:
/// rating, proximity and the user's favourite categories.
final rankedPlacesProvider = Provider<AsyncValue<List<Place>>>((ref) {
  final placesAsync = ref.watch(recommendedPlacesProvider);
  final category = ref.watch(exploreCategoryProvider);
  final from = ref.watch(searchCenterProvider);
  final radius = ref.watch(searchRadiusMetersProvider);
  final preferred = ref.watch(
        preferencesProvider.select((p) => p.valueOrNull?.favouriteCategories),
      ) ??
      const <PlaceCategory>{};
  return placesAsync.whenData(
    (places) => sortPlaces(
      places.where((p) => category == null || p.category == category),
      sort: PlaceSort.recommended,
      from: from,
      radiusMeters: radius,
      preferred: preferred,
    ),
  );
});

/// Places of the selected Explore category, top rated first.
final popularPlacesProvider = Provider<AsyncValue<List<Place>>>((ref) {
  final placesAsync = ref.watch(recommendedPlacesProvider);
  final category = ref.watch(exploreCategoryProvider);
  final from = ref.watch(searchCenterProvider);
  final radius = ref.watch(searchRadiusMetersProvider);
  return placesAsync.whenData(
    (places) => sortPlaces(
      places.where((p) => category == null || p.category == category),
      sort: PlaceSort.topRated,
      from: from,
      radiusMeters: radius,
    ),
  );
});

/// Places matching a search: the nearby places that match plus an online
/// search (names, kinds of places, towns). Falls back to the offline sample
/// places when the online search fails.
final searchResultsProvider =
    FutureProvider.autoDispose.family<List<Place>, String>((ref, query) async {
  final text = query.trim();
  if (text.isEmpty) return const [];
  final center = ref.read(searchCenterProvider);
  final nearby = ref.read(recommendedPlacesProvider).valueOrNull ?? const [];
  final results = <Place>{
    ...nearby.where((p) => placeMatches(p, text)),
  };
  try {
    results.addAll(
      await ref
          .read(placesRepositoryProvider)
          .searchPlaces(query: text, center: center),
    );
  } catch (_) {
    results.addAll(
      await MockPlacesRepository().searchPlaces(query: text, center: center),
    );
  }
  return results.toList();
});

/// Pictures of a place's location (best effort; empty when none are found).
final placePhotosProvider = FutureProvider.family<List<String>, Place>(
  (ref, place) async {
    try {
      return await ref.read(placesRepositoryProvider).getPlacePhotos(place);
    } catch (_) {
      return const <String>[];
    }
  },
);

/// The OSRM route from the user to a place.
final directionsRouteProvider =
    FutureProvider.family<DirectionsRoute, Place>((ref, place) {
  final user = ref.watch(userLatLngProvider);
  return DirectionsService()
      .getDirections(from: user ?? defaultCenter, to: place.location);
});

// ------------------------------------------------------- saved places

final savedPlacesRepositoryProvider = Provider<SavedPlacesRepository>(
  (ref) => FirestoreSavedPlacesRepository(),
);

/// Places the signed-in user saved, most recently saved first.
final savedPlacesProvider =
    AsyncNotifierProvider<SavedPlacesNotifier, List<Place>>(
  SavedPlacesNotifier.new,
);

class SavedPlacesNotifier extends AsyncNotifier<List<Place>> {
  @override
  Future<List<Place>> build() async {
    final user = await ref.watch(currentUserProvider.future);
    if (user == null) return const [];
    return ref.read(savedPlacesRepositoryProvider).load(user.id);
  }

  bool isSaved(Place place) =>
      state.valueOrNull?.contains(place) ?? false;

  /// Saves [place], or removes it when it is already saved. Returns whether
  /// the place is saved afterwards.
  Future<bool> toggle(Place place) async {
    final user = await ref.read(currentUserProvider.future);
    if (user == null) return false;
    final current = state.valueOrNull ?? const <Place>[];
    final saved = !current.contains(place);
    // Update the screen at once; undo when the write fails.
    state = AsyncData(
      saved ? [place, ...current] : current.where((p) => p != place).toList(),
    );
    final repo = ref.read(savedPlacesRepositoryProvider);
    try {
      saved ? await repo.add(user.id, place) : await repo.remove(user.id, place);
    } catch (_) {
      state = AsyncData(current);
      rethrow;
    }
    return saved;
  }
}

/// Whether [place] is in the saved places.
final isPlaceSavedProvider = Provider.family<bool, Place>(
  (ref, place) =>
      ref.watch(savedPlacesProvider).valueOrNull?.contains(place) ?? false,
);

// --------------------------------------------------------- preferences

final preferencesRepositoryProvider = Provider<PreferencesRepository>(
  (ref) => FirestorePreferencesRepository(),
);

/// Preferences of the signed-in user.
final preferencesProvider =
    AsyncNotifierProvider<PreferencesNotifier, UserPreferences>(
  PreferencesNotifier.new,
);

class PreferencesNotifier extends AsyncNotifier<UserPreferences> {
  @override
  Future<UserPreferences> build() async {
    final user = await ref.watch(currentUserProvider.future);
    if (user == null) return const UserPreferences();
    return ref.read(preferencesRepositoryProvider).load(user.id);
  }

  Future<void> setPreferences(UserPreferences preferences) async {
    state = AsyncData(preferences);
    final user = await ref.read(currentUserProvider.future);
    if (user == null) return;
    await ref.read(preferencesRepositoryProvider).save(user.id, preferences);
  }
}

// ------------------------------------------------------ notifications

final pushMessagingProvider = Provider<PushMessaging>(
  (ref) => FirebasePushMessaging(),
);

/// Keeps push notifications in line with the signed-in user's
/// "Recommendation alerts" preference.
final pushSyncProvider = FutureProvider<void>((ref) async {
  final user = await ref.watch(currentUserProvider.future);
  if (user == null) return;
  final enabled = ref.watch(
    preferencesProvider.select((p) => p.valueOrNull?.notifications),
  );
  if (enabled == null) return;
  await ref
      .read(pushMessagingProvider)
      .sync(userId: user.id, enabled: enabled);
});

/// Notifications received while the app is open.
final foregroundMessagesProvider = StreamProvider<String>(
  (ref) => ref.watch(pushMessagingProvider).foregroundMessages,
);

// ---------------------------------------------------------------- clock

/// Ticks every 30 seconds so "live / upcoming" labels stay current.
final clockProvider = StreamProvider<DateTime>((ref) async* {
  yield DateTime.now();
  yield* Stream.periodic(const Duration(seconds: 30), (_) => DateTime.now());
});

// ------------------------------------------------------------- location

/// The user's live position. Emits null when location is off or denied.
final userLocationProvider = StreamProvider<LatLng?>((ref) async* {
  try {
    final enabled = await Geolocator.isLocationServiceEnabled();
    if (!enabled) {
      yield null;
      return;
    }

    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.denied ||
        permission == LocationPermission.deniedForever) {
      yield null;
      return;
    }

    final first = await Geolocator.getCurrentPosition(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.high,
        timeLimit: Duration(seconds: 15),
      ),
    );
    yield LatLng(first.latitude, first.longitude);
  } catch (_) {
    yield null;
    return;
  }

  yield* Geolocator.getPositionStream(
    locationSettings: const LocationSettings(
      accuracy: LocationAccuracy.high,
      distanceFilter: 10, // metres moved before a new update
    ),
  ).map((p) => LatLng(p.latitude, p.longitude));
});

final userLatLngProvider = Provider<LatLng?>(
  (ref) => ref.watch(userLocationProvider).valueOrNull,
);

/// True once we know the location is unavailable (not while still loading).
final locationUnavailableProvider = Provider<bool>((ref) {
  final loc = ref.watch(userLocationProvider);
  return !loc.isLoading && loc.valueOrNull == null;
});

// -------------------------------------------------------------- filters

enum EventFilter { all, live, upcoming }

final eventFilterProvider = StateProvider<EventFilter>((ref) => EventFilter.all);

/// null means "all venue types".
final venueTypeFilterProvider = StateProvider<VenueType?>((ref) => null);

final radiusKmProvider = StateProvider<double>((ref) => 5.0);

// ------------------------------------------------------------- derived

/// Events after the Live / Upcoming filter, ended ones removed, live first.
final visibleEventsProvider = Provider<AsyncValue<List<LiveEvent>>>((ref) {
  final eventsAsync = ref.watch(eventsProvider);
  final now = ref.watch(clockProvider).valueOrNull ?? DateTime.now();
  final filter = ref.watch(eventFilterProvider);

  return eventsAsync.whenData((events) {
    final list = events.where((e) {
      final status = e.statusAt(now);
      if (status == EventStatus.ended) return false;
      return switch (filter) {
        EventFilter.all => true,
        EventFilter.live => status == EventStatus.live,
        EventFilter.upcoming => status == EventStatus.upcoming,
      };
    }).toList();

    list.sort((a, b) {
      final aLive = a.statusAt(now) == EventStatus.live ? 0 : 1;
      final bLive = b.statusAt(now) == EventStatus.live ? 0 : 1;
      if (aLive != bLive) return aLive.compareTo(bLive);
      return a.start.compareTo(b.start);
    });
    return list;
  });
});

/// Venues near one event, filtered by type and radius, nearest first.
/// Distances from the user update live as they move.
///
/// When the backend exists this becomes a PostGIS query (ST_DWithin) instead
/// of filtering on the device.
final nearbyVenuesProvider =
    Provider.family<AsyncValue<List<NearbyVenue>>, LiveEvent>((ref, event) {
  final venuesAsync = ref.watch(venuesProvider);
  final user = ref.watch(userLatLngProvider);
  final type = ref.watch(venueTypeFilterProvider);
  final radiusMeters = ref.watch(radiusKmProvider) * 1000;

  return venuesAsync.whenData((venues) {
    final result = <NearbyVenue>[];
    for (final v in venues) {
      if (type != null && v.type != type) continue;
      final fromEvent = metersBetween(v.location, event.location);
      if (fromEvent > radiusMeters) continue;
      result.add(NearbyVenue(
        venue: v,
        metersFromEvent: fromEvent,
        metersFromUser: user == null ? null : metersBetween(v.location, user),
      ));
    }
    result.sort((a, b) => a.metersFromEvent.compareTo(b.metersFromEvent));
    return result;
  });
});
