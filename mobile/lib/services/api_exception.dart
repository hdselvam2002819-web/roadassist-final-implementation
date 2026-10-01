class ApiException implements Exception {
  const ApiException(this.userMessage, {this.fieldErrors = const {}});

  final String userMessage;

  final Map<String, List<String>> fieldErrors;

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
