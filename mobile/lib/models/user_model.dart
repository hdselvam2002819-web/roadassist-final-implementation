class UserModel {
  const UserModel({
    required this.id,
    required this.username,
    required this.email,
    required this.role,
    required this.phoneNumber,
    required this.isEmailVerified,
    this.profileImage,
  });

  final int id;
  final String username;
  final String email;
  final String role;
  final String phoneNumber;
  final bool isEmailVerified;
  final String? profileImage;

  factory UserModel.fromJson(Map<String, dynamic> json) {
    return UserModel(
      id: json['id'] as int,
      username: json['username'] as String,
      email: json['email'] as String,
      role: json['role'] as String,
      phoneNumber: json['phone_number'] as String,
      isEmailVerified: json['is_email_verified'] as bool,
      profileImage: json['profile_image'] as String?,
    );
  }
}
