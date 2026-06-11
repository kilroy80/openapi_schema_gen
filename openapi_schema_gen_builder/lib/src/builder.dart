import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:build/build.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:glob/glob.dart';
import 'package:source_gen/source_gen.dart';

Builder openapiSchemaPartBuilder(BuilderOptions options) => OpenapiSchemaPartBuilder();
Builder openapiSchemaMergeBuilder(BuilderOptions options) => OpenapiSchemaMergeBuilder(options);

class OpenapiSchemaPartBuilder implements Builder {
  @override
  Map<String, List<String>> get buildExtensions => {
    '.dart': ['.openapi_part.json']
  };

  @override
  Future<void> build(BuildStep buildStep) async {
    final String inputPath = buildStep.inputId.path;
    if (inputPath.endsWith('.freezed.dart') || inputPath.endsWith('.g.dart') || inputPath.endsWith('.openapi_part.json')) {
      return; 
    }

    final library = await buildStep.inputLibrary;
    final libraryReader = LibraryReader(library);
    
    final schemas = <String, dynamic>{};
    final paths = <String, dynamic>{};

    final modelChecker = const TypeChecker.fromUrl(
      'package:openapi_schema_gen_annotations/openapi_schema_gen_annotations.dart#OpenApiModel'
    );
    final routeChecker = const TypeChecker.fromUrl(
      'package:openapi_schema_gen_annotations/openapi_schema_gen_annotations.dart#OpenApiRoute'
    );

    final String fileContent = await buildStep.readAsString(buildStep.inputId);

    for (final classElement in libraryReader.classes) {
      if (!modelChecker.hasAnnotationOf(classElement)) continue;
      final rawClassName = classElement.name;
      if (rawClassName == null || rawClassName.isEmpty) continue;
      final String className = rawClassName;

      final properties = _parseFieldsRobust(className, fileContent, classElement);
      schemas[className] = {
        "type": "object",
        "properties": properties,
      };
    }

    for (final annotated in libraryReader.annotatedWith(routeChecker)) {
      final ConstantReader reader = annotated.annotation;
      final path = reader.read('path').stringValue;
      final method = reader.read('method').stringValue.toLowerCase();
      final summary = reader.read('summary').stringValue;
      
      final reqReader = reader.read('requestSchema');
      final resReader = reader.read('responseSchema');
      
      final DartType? reqType = reqReader.isNull ? null : reqReader.typeValue;
      final DartType? resType = resReader.isNull ? null : resReader.typeValue;

      final requestSchemaName = reqType?.getDisplayString(withNullability: false);
      final responseSchemaName = resType?.getDisplayString(withNullability: false);

      final headersReader = reader.read('headers');
      final parameters = <dynamic>[];

      if (!headersReader.isNull && headersReader.isMap) {
        headersReader.mapValue.forEach((keyObj, valueObj) {
          final headerName = keyObj?.toStringValue();
          final headerDesc = valueObj?.toStringValue();
          if (headerName != null && headerDesc != null) {
            parameters.add({
              "name": headerName,
              "in": "header",
              "required": true,
              "description": headerDesc,
              "schema": {"type": "string"}
            });
          }
        });
      }

      bool hasRequestBody = false;
      if (reqType != null && requestSchemaName != null) {
        if (method == 'get') {
          if (reqType is InterfaceType) {
            final reqElement = reqType.element;
            if (reqElement is InterfaceElement) { 
              final reqProperties = _parseFieldsRobust(requestSchemaName, fileContent, reqElement);
              reqProperties.forEach((fieldName, schemaSpecs) {
                final isNullable = reqElement.fields
                    .any((f) => f.name == fieldName && f.type.getDisplayString(withNullability: true).endsWith('?'));
                parameters.add({
                  "name": fieldName,
                  "in": "query",
                  "required": !isNullable,
                  "description": "$fieldName 파라미터",
                  "schema": schemaSpecs,
                });
              });
            }
          }
        } else {
          hasRequestBody = true;
        }
      }

      final responses = <String, dynamic>{};
      if (resType != null && responseSchemaName != null) {
        responses["200"] = {
          "description": "Success",
          "content": {
            "application/json": {
              "schema": {"\$ref": "#/components/schemas/$responseSchemaName"}
            }
          }
        };
      } else {
        responses["204"] = {"description": "No Content"};
      }

      final methodSpec = <String, dynamic>{
        "summary": summary,
        "responses": responses,
      };

      if (parameters.isNotEmpty) methodSpec["parameters"] = parameters;
      if (hasRequestBody) {
        methodSpec["requestBody"] = {
          "required": true,
          "content": {
            "application/json": {
              "schema": {"\$ref": "#/components/schemas/$requestSchemaName"}
            }
          }
        };
      }

      paths.putIfAbsent(path, () => <String, dynamic>{});
      paths[path][method] = methodSpec;
    }

    final partData = {"schemas": schemas, "paths": paths};
    final outAsset = buildStep.inputId.changeExtension('.openapi_part.json');
    await buildStep.writeAsString(outAsset, jsonEncode(partData));
  }
}

Map<String, dynamic> _parseFieldsRobust(String className, String fileContent, InterfaceElement element) {
  final properties = <String, dynamic>{};
  try {
    final factoryHeaderRegex = RegExp('factory\\s+$className(?:\\.named)?\\s*\\(');
    final match = factoryHeaderRegex.firstMatch(fileContent);

    if (match != null) {
      final int startIdx = match.end; 
      int openBrackets = 1;
      int endIdx = startIdx;
      
      while (openBrackets > 0 && endIdx < fileContent.length) {
        final char = fileContent[endIdx];
        if (char == '(') openBrackets++;
        if (char == ')') openBrackets--;
        if (openBrackets == 0) break;
        endIdx++;
      }

      final String paramBlock = fileContent.substring(startIdx, endIdx);
      final List<String> params = [];
      int currentParamStart = 0;
      int innerBracketCount = 0;

      for (var i = 0; i < paramBlock.length; i++) {
        final char = paramBlock[i];
        if (char == '(') innerBracketCount++;
        if (char == ')') innerBracketCount--;
        if ((char == ',' && innerBracketCount == 0) || i == paramBlock.length - 1) {
          final pText = paramBlock.substring(currentParamStart, i == paramBlock.length - 1 ? i + 1 : i).trim();
          if (pText.isNotEmpty) params.add(pText);
          currentParamStart = i + 1;
        }
      }

      for (var param in params) {
        var cleanParam = param.replaceAll(RegExp('@[A-Za-z0-9_]+\\([^)]*\\)'), '');
        cleanParam = cleanParam.replaceAll(RegExp('@[A-Za-z0-9_]+'), '');
        cleanParam = cleanParam.replaceAll('required', '').replaceAll('final', '').replaceAll('this.', '').trim();
        cleanParam = cleanParam.replaceAll(RegExp('\\s+'), ' ');
        
        if (cleanParam.isEmpty || cleanParam.startsWith('//')) continue;

        final parts = cleanParam.split(' ');
        if (parts.length >= 2) {
          final pName = parts[parts.length - 1].replaceAll(';', '').replaceAll(',', '').trim();
          final typeStr = parts[parts.length - 2].trim();
          if (pName.startsWith('_') || pName == 'String' || pName == 'int' || pName == 'bool') continue;

          if (typeStr.contains('int')) {
            properties[pName] = {"type": "integer"};
          } else if (typeStr.contains('double') || typeStr.contains('num')) {
            properties[pName] = {"type": "number", "format": "float"};
          } else if (typeStr.contains('bool')) {
            properties[pName] = {"type": "boolean"};
          } else if (typeStr.contains('List')) {
            properties[pName] = {"type": "array", "items": {"type": "string"}};
          } else {
            var matchedEnumValues = _findEnumValuesRobust(typeStr, element);
            if (matchedEnumValues != null) {
              properties[pName] = {
                "type": "string",
                "enum": matchedEnumValues
              };
            } else {
              properties[pName] = {"type": "string"};
            }
          }
        }
      }
    }
  } catch (_) {}

  if (properties.isEmpty) {
    for (final field in element.fields) {
      final rawFieldName = field.name;
      if (rawFieldName == null || rawFieldName.isEmpty) continue;
      if (field.isStatic || rawFieldName.startsWith('_')) continue;
      properties[rawFieldName] = _parseType(field.type);
    }
  }
  return properties;
}

List<String>? _findEnumValuesRobust(String typeName, InterfaceElement currentElement) {
  try {
    final library = currentElement.library;

    for (final child in library.children) {
      if (child is EnumElement && child.name == typeName) {
        return child.fields
            .where((f) => f.isEnumConstant)
            .map((f) => f.name)
            .whereType<String>()
            .toList();
      }
    }

    final dynamic namespace = (library as dynamic).exportNamespace;
    final Element? targetElement = namespace.map[typeName];
    if (targetElement is EnumElement) {
      return targetElement.fields
          .where((f) => f.isEnumConstant)
          .map((f) => f.name)
          .whereType<String>()
          .toList();
    }
  } catch (_) {}
  
  return null;
}

class OpenapiSchemaMergeBuilder implements Builder {
  final BuilderOptions options;

  OpenapiSchemaMergeBuilder(this.options);

  @override
  Map<String, List<String>> get buildExtensions => {
    '.dart': ['.openapi_merged_cache.json'] 
  };

  @override
  Future<void> build(BuildStep buildStep) async {
    final String inputPath = buildStep.inputId.path;
    if (inputPath.endsWith('.freezed.dart') || inputPath.endsWith('.g.dart') || inputPath.endsWith('.openapi_part.json')) {
      return; 
    }

    final String outputPath = options.config['output_path'] as String? ?? 'lib/api_spec.openapi.dart';

    final mergedSchemas = <String, dynamic>{};
    final mergedPaths = <String, dynamic>{};

    final partFiles = buildStep.findAssets(Glob('**/*.openapi_part.json'));

    await for (final inputId in partFiles) {
      final content = await buildStep.readAsString(inputId);
      if (content.trim().isEmpty) continue;

      try {
        final Map<String, dynamic> json = jsonDecode(content);
        if (json['schemas'] != null) mergedSchemas.addAll(json['schemas']);
        if (json['paths'] != null) {
          final Map<String, dynamic> filePaths = json['paths'];
          filePaths.forEach((path, methods) {
            mergedPaths.putIfAbsent(path, () => <String, dynamic>{});
            (mergedPaths[path] as Map).addAll(methods);
          });
        }
      } catch (_) {}
    }

    final swaggerDoc = {
      "openapi": "3.0.0",
      "info": {"title": "OpenAPI Specification", "version": "1.0.0"},
      "paths": mergedPaths,
      "components": {"schemas": mergedSchemas}
    };

    final JsonEncoder encoder = const JsonEncoder.withIndent('  ');
    final String jsonResult = encoder.convert(swaggerDoc);

    try {
      final dartFile = File(outputPath);
      final directory = dartFile.parent;
      if (!await directory.exists()) {
        await directory.create(recursive: true);
      }
      
      final String dartCode = '''
// GENERATED CODE - DO NOT MODIFY BY HAND
const String openApiSpec = r\'\'\'$jsonResult\'\'\';
''';
      await dartFile.writeAsString(dartCode);
    } catch (e) {
      log.warning('File write Error: \$e');
    }
    
    final outAsset = buildStep.inputId.changeExtension('.openapi_merged_cache.json');
    await buildStep.writeAsString(outAsset, jsonResult);
  }
}

Map<String, dynamic> _parseType(DartType type) {
  Element? element;
  if (type is InterfaceType) element = type.element;
  if (element != null && element.kind.name == 'ENUM') {
    try {
      final enumValues = (element as dynamic).fields
          .where((f) => f.isEnumConstant == true)
          .map((f) => f.name.toString())
          .toList();
      return {"type": "string", "enum": enumValues};
    } catch (_) {}
  }
  final typeName = type.getDisplayString(withNullability: false);
  if (typeName == 'int') return {"type": "integer"};
  if (typeName == 'double') return {"type": "number", "format": "float"};
  if (typeName == 'bool') return {"type": "boolean"};
  if (typeName.startsWith('List<')) return {"type": "array", "items": {"type": "string"}};
  return {"type": "string"};
}