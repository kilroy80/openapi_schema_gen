library openapi_schema_gen_annotations;

class OpenApiModel {
  const OpenApiModel();
}

class OpenApiRoute {
  final String path;
  final String method;
  final String summary;
  final Map<String, String>? headers;
  final Type? requestSchema;
  final Type? responseSchema; 

  const OpenApiRoute({
    required this.path,
    required this.method,
    required this.summary,
    this.headers,
    this.requestSchema,
    this.responseSchema,
  });
}