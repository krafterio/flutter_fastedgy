/*
 * Copyright Krafter SAS <developer@krafter.io>
 * MIT License (see LICENSE file).
 */

/// Represents metadata for a single field in a model
class MetadataField {
  final String name;
  final String label;
  final String type;
  final bool readonly;
  final bool required;
  final bool searchable;
  final bool extra;

  /// Whether the server holds this text in several languages and answers the
  /// one of the request.
  final bool translatable;
  final List<String> filterOperators;
  final String? target;
  final List<String>? targets;

  /// The relation of [target] leading back to this field's model, when the
  /// server knows one (`owner` for `owned_households`).
  final String? inverse;
  final Map<String, String>? choices;

  /// The value a new record starts with when none is given.
  final Object? defaultValue;

  /// Template to interpolate as a provisional value while the server-generated
  /// one is missing (e.g. `DRAFT-{seq}` on a business reference).
  ///
  /// Set on a `readonly` field the server fills in on save: a record created
  /// offline has nothing to display for it until its create is replayed.
  final String? localPlaceholder;

  const MetadataField({
    required this.name,
    required this.label,
    required this.type,
    required this.readonly,
    required this.required,
    required this.searchable,
    required this.extra,
    required this.filterOperators,
    this.translatable = false,
    this.target,
    this.targets,
    this.inverse,
    this.choices,
    this.defaultValue,
    this.localPlaceholder,
  });

  /// Resolve the human-readable label of a choice value (returns the raw value
  /// when the field has no choices or the value is unknown).
  String choiceLabel(Object? value) {
    if (value == null) return '';
    return choices?[value.toString()] ?? value.toString();
  }

  /// Create a MetadataField from JSON
  factory MetadataField.fromJson(Map<String, dynamic> json) {
    return MetadataField(
      name: json['name'] as String,
      label: json['label'] as String,
      type: json['type'] as String,
      readonly: json['readonly'] as bool,
      required: json['required'] as bool,
      searchable: json['searchable'] as bool,
      extra: json['extra'] as bool,
      translatable: json['translatable'] as bool? ?? false,
      filterOperators: (json['filter_operators'] as List<dynamic>)
          .map((e) => e as String)
          .toList(),
      target: json['target'] as String?,
      targets: (json['targets'] as List<dynamic>?)
          ?.map((e) => e as String)
          .toList(),
      inverse: json['inverse'] as String?,
      choices: (json['choices'] as Map<String, dynamic>?)?.map(
        (key, value) => MapEntry(key, value as String),
      ),
      defaultValue: json['default'],
      localPlaceholder: json['local_placeholder'] as String?,
    );
  }

  /// Convert to JSON
  Map<String, dynamic> toJson() {
    return {
      'name': name,
      'label': label,
      'type': type,
      'readonly': readonly,
      'required': required,
      'searchable': searchable,
      'extra': extra,
      'translatable': translatable,
      'filter_operators': filterOperators,
      'target': target,
      'targets': targets,
      'inverse': inverse,
      'choices': choices,
      'default': defaultValue,
      'local_placeholder': localPlaceholder,
    };
  }
}

/// Represents metadata for a model
class MetadataModel {
  final String name;
  final String apiName;
  final String label;
  final String labelPlural;
  final bool searchable;

  /// Source fields aggregated into the fulltext search field (server-driven).
  final List<String> searchableFields;

  /// Name of the fulltext search field (e.g. `search_value`), when searchable.
  final String? searchField;
  final bool sortable;
  final String? sortableField;

  /// Whether the client may replicate/sync this model offline (server-driven).
  final bool synchronizable;

  /// How much of the model to mirror (server-driven): `full` pulls a manifest
  /// of every record then the delta, `partial` pre-downloads nothing and keeps
  /// whatever the reads returned, `none` does not replicate.
  ///
  /// Writes buffer in both replicated modes — this governs reads only.
  final String synchronizableMode;
  final Map<String, MetadataField> fields;

  const MetadataModel({
    required this.name,
    required this.apiName,
    required this.label,
    required this.labelPlural,
    required this.searchable,
    required this.sortable,
    required this.fields,
    this.searchableFields = const [],
    this.searchField,
    this.sortableField,
    this.synchronizable = false,
    this.synchronizableMode = 'none',
  });

  /// Whether the mirror is filled opportunistically by the reads instead of a
  /// full manifest pull.
  bool get isPartiallySynchronizable => synchronizableMode == 'partial';

  /// Whether a record reads differently from one language to the next.
  bool get isTranslatable => fields.values.any((field) => field.translatable);

  /// Fields declaring a provisional value for an offline create.
  Iterable<MetadataField> get placeholderFields =>
      fields.values.where((field) => field.localPlaceholder != null);

  /// Create a MetadataModel from JSON
  factory MetadataModel.fromJson(Map<String, dynamic> json) {
    final fieldsJson = json['fields'] as Map<String, dynamic>;
    final fields = fieldsJson.map(
      (key, value) =>
          MapEntry(key, MetadataField.fromJson(value as Map<String, dynamic>)),
    );

    return MetadataModel(
      name: json['name'] as String,
      apiName: json['api_name'] as String,
      label: json['label'] as String,
      labelPlural: json['label_plural'] as String,
      searchable: json['searchable'] as bool,
      searchableFields:
          (json['searchable_fields'] as List?)?.cast<String>() ?? const [],
      searchField: json['search_field'] as String?,
      sortable: json['sortable'] as bool,
      sortableField: json['sortable_field'] as String?,
      synchronizable: json['synchronizable'] as bool? ?? false,
      synchronizableMode: json['synchronizable_mode'] as String? ?? 'none',
      fields: fields,
    );
  }

  /// Convert to JSON
  Map<String, dynamic> toJson() {
    return {
      'name': name,
      'api_name': apiName,
      'label': label,
      'label_plural': labelPlural,
      'searchable': searchable,
      'searchable_fields': searchableFields,
      'search_field': searchField,
      'sortable': sortable,
      'sortable_field': sortableField,
      'synchronizable': synchronizable,
      'synchronizable_mode': synchronizableMode,
      'fields': fields.map((key, value) => MapEntry(key, value.toJson())),
    };
  }
}
