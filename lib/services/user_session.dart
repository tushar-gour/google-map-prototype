/// Holds the current user's identity for the session.
/// The sanitized name is used as the MongoDB collection prefix.
class UserSession {
  static final UserSession _instance = UserSession._();
  factory UserSession() => _instance;
  UserSession._();

  String _rawName = '';
  String _sanitizedName = '';

  /// Call once after the user enters their name.
  void setName(String fullName) {
    _rawName = fullName.trim();
    _sanitizedName = _rawName.replaceAll(RegExp(r'\s+'), '_').toLowerCase();
  }

  /// Original display name.
  String get displayName => _rawName;

  /// Name with spaces → underscores, lowercased. Used for collection names.
  String get collectionKey => _sanitizedName;

  /// e.g. `john_doe_data_points`
  String get dataPointsCollection => '${_sanitizedName}_data_points';

  /// e.g. `john_doe_tracks`
  String get tracksCollection => '${_sanitizedName}_tracks';

  bool get isSet => _sanitizedName.isNotEmpty;
}
