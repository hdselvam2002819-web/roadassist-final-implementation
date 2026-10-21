class ApiException implements Exception {
  const ApiException(
    this.userMessage, {
    this.fieldErrors = const {},
    this.statusCode,
  });

  final String userMessage;

  final Map<String, List<String>> fieldErrors;

  final int? statusCode;

  String? firstErrorFor(String fieldName) {
    final errors = fieldErrors[fieldName];

    if (errors == null || errors.isEmpty) {
      return null;
    }

    return errors.first;
  }

  @override
  String toString() => userMessage;
}
