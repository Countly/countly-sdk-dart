part of '../main.dart';

/// Named user properties for [UsersModule.setProperties].
class NamedUserProperty {
  static const name = 'name';
  static const username = 'username';
  static const email = 'email';
  static const organization = 'organization';
  static const phone = 'phone';
  static const picture = 'picture';
  static const gender = 'gender';
  static const byear = 'byear';
}

@internal
class UserData {
  static Map<String, dynamic> push(List<dynamic> values) => {'\$push': values};
  static Map<String, dynamic> addToSet(List<dynamic> values) => {'\$addToSet': values};
  static Map<String, dynamic> pull(List<dynamic> values) => {'\$pull': values};

  /// Builds the `$mul` modifier that multiplies a property by [value].
  static Map<String, dynamic> multiply(int value) => {'\$mul': value};

  /// Combines a change of a custom property with the one that waits for its request. A new value replaces a waiting one,
  /// values of the same list modifier are added to it, and multiplications multiply. Returns null when the two changes
  /// have to be sent one after the other.
  static Object? combine(Object? pending, Object? change) {
    final modifier = _modifierOf(change);
    if (pending == null || (modifier == null && _modifierOf(pending) == null)) return change;
    if (modifier == null || modifier != _modifierOf(pending)) return null;

    final before = (pending as Map)[modifier];
    final now = (change as Map)[modifier];
    if (before is List && now is List) {
      return {
        modifier: [...before, ...now]
      };
    }
    if (modifier == '\$mul' && before is num && now is num) {
      return {modifier: before * now};
    }
    return null;
  }

  /// The modifier of a change like `{'$push': [...]}`, or null for a plain value.
  static String? _modifierOf(Object? change) {
    if (change is! Map || change.length != 1) return null;
    final key = change.keys.first;
    return key is String && key.startsWith('\$') ? key : null;
  }
}

class UsersModule {
  final CountlyInstance _inst;
  UsersModule(this._inst);

  /// Caches user properties. Merges with existing properties.
  /// Cache is flushed to request queue when an event is recorded or internal timer fires.
  Future<void> setProperties(Map<String, dynamic> props) async {
    if (_inst._guardDisposed('users.setProperties')) return;
    _inst.L.d('Setting user properties: [${props.toString()}]');
    if (!_inst.hasConsentInternal()) {
      _inst.L.w('Attempt to set user properties without consent');
      return;
    }
    if (_inst._sbs?.trackingEnabled == false) {
      _inst.L.d('Tracking disabled (SBS), skipping setting user properties');
      return;
    }
    await _inst._ingestUserProperties(props);
    _inst.L.d(
        'User properties merged. Named=${_inst._userPropertiesNamedCache.keys.length} Custom=${_inst._customUserPropertiesCache.keys.length}');
    await _inst._bundleEventQueue();

    final totalCachedSize = _inst._userPropertiesNamedCache.length + _inst._customUserPropertiesCache.length;
    final cacheLimit = _inst._sbs!.userPropertiesCacheLimit;
    if (totalCachedSize >= cacheLimit) {
      _inst.L.d('User properties cache limit reached [$totalCachedSize] >= [$cacheLimit], processing early');
      await _inst._enqueueUserPropertiesCache();
    }
  }

  // Add values to a user property array
  Future<void> pushToArray(String key, List<dynamic> values) async {
    await setProperties({key: UserData.push(values)});
  }

  // Add values to a user property array only if they are not already present
  Future<void> addToSet(String key, List<dynamic> values) async {
    await setProperties({key: UserData.addToSet(values)});
  }

  // Remove values from a user property array
  Future<void> pullFromArray(String key, List<dynamic> values) async {
    await setProperties({key: UserData.pull(values)});
  }

  /// Multiplies a numeric custom user property by [value] on the server.
  Future<void> multiply(String key, int value) async {
    await setProperties({key: UserData.multiply(value)});
  }
}
