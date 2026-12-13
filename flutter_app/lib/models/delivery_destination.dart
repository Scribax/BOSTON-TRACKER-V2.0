class DeliveryDestination {
  final String deliveryId;
  final String deliveryName;
  final double latitude;
  final double longitude;
  final String? label;
  final String? assignedBy;
  final DateTime assignedAt;
  final String? rawAssignedAt;

  const DeliveryDestination({
    required this.deliveryId,
    required this.deliveryName,
    required this.latitude,
    required this.longitude,
    required this.assignedAt,
    this.rawAssignedAt,
    this.label,
    this.assignedBy,
  });

  factory DeliveryDestination.fromJson(Map<String, dynamic> json) {
    final raw = json['assignedAt']?.toString();
    return DeliveryDestination(
      deliveryId: json['deliveryId'] ?? '',
      deliveryName: json['deliveryName'] ?? '',
      latitude: (json['latitude'] as num?)?.toDouble() ?? 0,
      longitude: (json['longitude'] as num?)?.toDouble() ?? 0,
      label: json['label'],
      assignedBy: json['assignedBy'],
      rawAssignedAt: raw,
      assignedAt: raw != null ? DateTime.parse(raw) : DateTime.now(),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'deliveryId': deliveryId,
      'deliveryName': deliveryName,
      'latitude': latitude,
      'longitude': longitude,
      'label': label,
      'assignedBy': assignedBy,
      'assignedAt': rawAssignedAt ?? assignedAt.toIso8601String(),
    };
  }
}
