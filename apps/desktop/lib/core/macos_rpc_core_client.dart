import 'dart:convert';

import 'package:flutter/services.dart';

import 'core_client.dart';
import 'core_models.dart';

class MacOSRPCCoreClient implements OchesCoreClient {
  const MacOSRPCCoreClient({
    this.channel = const MethodChannel('com.oches.core/rpc'),
    this.workspaceId = 'default',
  });

  final MethodChannel channel;
  final String workspaceId;

  Future<Map<String, dynamic>> _invoke(
    String operation, {
    String? requestId,
    Map<String, dynamic> payload = const {},
  }) async {
    final envelope = <String, dynamic>{
      'protocolMajor': 1,
      'protocolMinor': 0,
      'workspaceId': workspaceId,
      'requestId': requestId ?? 'req-${DateTime.now().microsecondsSinceEpoch}',
      'operation': operation,
      'payload': payload,
    };
    final String? raw;
    try {
      raw = await channel
          .invokeMethod<String>('dispatch', jsonEncode(envelope))
          .timeout(const Duration(seconds: 6));
    } on PlatformException catch (err) {
      throw CoreUnavailableException(err.message ?? 'Core XPC unavailable.');
    } on MissingPluginException {
      throw const CoreUnavailableException('Core XPC channel unavailable.');
    } on Exception catch (err) {
      throw CoreUnavailableException(err.toString());
    }

    if (raw == null || raw.isEmpty) {
      throw const CoreUnavailableException('Core returned an empty response.');
    }
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const CoreUnavailableException('Malformed Core response.');
    }
    if (decoded['ok'] != true) {
      final code = decoded['code'] ?? 'UNAVAILABLE';
      final detail = decoded['detail'];
      throw CoreUnavailableException(
        detail == null ? '$code' : '$code ($detail)',
      );
    }
    return decoded;
  }

  static RevisionRef _parseRevision(dynamic raw) {
    final map = raw as Map<String, dynamic>;
    return RevisionRef(
      objectId: map['objectId'] as String,
      storeGeneration: map['storeGeneration'] as String,
      revision: map['revision'].toString(),
    );
  }

  static TaskUiState _parseTaskState(String? raw) {
    for (final state in TaskUiState.values) {
      if (state.name == raw) return state;
    }
    return TaskUiState.unknown;
  }

  static CapabilityBadgeStatus _parseCapabilityStatus(String? raw) {
    switch (raw) {
      case 'supported':
        return CapabilityBadgeStatus.supported;
      case 'unsupported':
        return CapabilityBadgeStatus.unsupported;
      default:
        return CapabilityBadgeStatus.unknown;
    }
  }

  static MappingFidelity _parseFidelity(String? raw) {
    switch (raw) {
      case 'exact':
        return MappingFidelity.exact;
      case 'lossy':
        return MappingFidelity.lossy;
      case 'unsupported':
        return MappingFidelity.unsupported;
      default:
        return MappingFidelity.unknown;
    }
  }

  static CostStatus _parseCostStatus(String? raw) {
    switch (raw) {
      case 'AUTHORITATIVE_BILLING':
        return CostStatus.authoritativeBilling;
      case 'PROVIDER_REPORTED_ESTIMATE':
        return CostStatus.providerReportedEstimate;
      case 'RATE_TABLE_ESTIMATE':
        return CostStatus.rateTableEstimate;
      case 'SUBSCRIPTION_INCLUDED':
        return CostStatus.subscriptionIncluded;
      default:
        return CostStatus.unknown;
    }
  }

  static ExecutionAttemptView _parseAttempt(Map<String, dynamic> map) {
    return ExecutionAttemptView(
      runId: map['runId'] as String,
      taskId: map['taskId'] as String,
      attemptId: map['attemptId'] as String,
      providerName: map['providerName'] as String? ?? 'unknown',
      taskState: _parseTaskState(map['taskState'] as String?),
      events: ((map['events'] as List?) ?? const []).cast<String>(),
      outputTruncated: map['outputTruncated'] == true,
      droppedEventsCount: (map['droppedEventsCount'] as num?)?.toInt() ?? 0,
      cursorSequence: (map['cursorSequence'] as num?)?.toInt() ?? 0,
      cursorExpired: map['cursorExpired'] == true,
    );
  }

  @override
  Future<CoreInspectionSnapshot> connectAndInspect() async {
    try {
      final resp = await _invoke('connectAndInspect');
      final activeRaw = resp['activeAttempt'];
      return CoreInspectionSnapshot(
        connected: resp['connected'] == true,
        workspaceId: resp['workspaceId'] as String? ?? workspaceId,
        protocolVersion: resp['protocolVersion'] as String? ?? '1.0',
        activeAttempt: activeRaw is Map<String, dynamic>
            ? _parseAttempt(activeRaw)
            : null,
      );
    } on CoreUnavailableException {
      return const CoreInspectionSnapshot(
        connected: false,
        workspaceId: '',
        protocolVersion: 'unavailable',
        activeAttempt: null,
      );
    }
  }

  @override
  Future<ScopePreviewDraft> previewScope(String workspacePath) async {
    final resp = await _invoke(
      'previewScope',
      payload: {'workspacePath': workspacePath},
    );
    return ScopePreviewDraft(
      workspaceId: resp['workspaceId'] as String,
      workspacePath: resp['workspacePath'] as String,
      scopeDigest: resp['scopeDigest'] as String,
      includedFileCount: (resp['includedFileCount'] as num).toInt(),
      excludedPatterns: ((resp['excludedPatterns'] as List?) ?? const [])
          .cast<String>(),
      symlinkPaths: ((resp['symlinkPaths'] as List?) ?? const [])
          .cast<String>(),
    );
  }

  @override
  Future<ProjectProfileSummary> analyzeWorkspace({
    required String scopeDigest,
    required String requestId,
  }) async {
    final resp = await _invoke(
      'analyzeWorkspace',
      requestId: requestId,
      payload: {'scopeDigest': scopeDigest},
    );
    return ProjectProfileSummary(
      profileRevision: _parseRevision(resp['profileRevision']),
      limitsReached: resp['limitsReached'] == true,
      partial: resp['partial'] == true,
      summaryNote: resp['summaryNote'] as String? ?? '',
      uncertainties: ((resp['uncertainties'] as List?) ?? const [])
          .cast<String>(),
    );
  }

  @override
  Future<List<RecommendationCandidate>> fetchRecommendations(
    RevisionRef profileRevision,
  ) async {
    final resp = await _invoke(
      'fetchRecommendations',
      payload: {
        'profileRevision': {
          'objectId': profileRevision.objectId,
          'storeGeneration': profileRevision.storeGeneration,
          'revision': profileRevision.revision,
        },
      },
    );
    final rawList = (resp['candidates'] as List?) ?? const [];
    return rawList.cast<Map<String, dynamic>>().map((item) {
      return RecommendationCandidate(
        patternId: item['patternId'] as String,
        title: item['title'] as String,
        isSingleAgentBaseline: item['isSingleAgentBaseline'] == true,
        capabilityStatus: _parseCapabilityStatus(
          item['capabilityStatus'] as String?,
        ),
        executableSupported: item['executableSupported'] == true,
        claim: item['claim'] as String? ?? '',
        alternativeNote: item['alternativeNote'] as String? ?? '',
        uncertainties: ((item['uncertainties'] as List?) ?? const [])
            .cast<String>(),
      );
    }).toList();
  }

  @override
  Future<TemplateDraftState> validateTemplateDraft(
    TemplateDraftState draft,
  ) async {
    final resp = await _invoke(
      'validateTemplateDraft',
      payload: {
        'instanceId': draft.instanceId,
        'canonicalRevision': {
          'objectId': draft.canonicalRevision.objectId,
          'storeGeneration': draft.canonicalRevision.storeGeneration,
          'revision': draft.canonicalRevision.revision,
        },
        'draftBody': draft.draftBody,
      },
    );
    return TemplateDraftState(
      instanceId: resp['instanceId'] as String,
      canonicalRevision: _parseRevision(resp['canonicalRevision']),
      draftBody: resp['draftBody'] as String,
      localDraftDirty: resp['localDraftDirty'] == true,
      stale: resp['stale'] == true,
      validated: resp['validated'] == true,
      validationErrors: ((resp['validationErrors'] as List?) ?? const [])
          .cast<String>(),
    );
  }

  @override
  Future<ExportDiffPlan> planConfigExport({
    required RevisionRef instanceRevision,
  }) async {
    final resp = await _invoke(
      'planConfigExport',
      payload: {
        'instanceRevision': {
          'objectId': instanceRevision.objectId,
          'storeGeneration': instanceRevision.storeGeneration,
          'revision': instanceRevision.revision,
        },
      },
    );
    final rawMappings = (resp['mappings'] as List?) ?? const [];
    return ExportDiffPlan(
      planId: resp['planId'] as String,
      planDigest: resp['planDigest'] as String,
      instanceRevision: _parseRevision(resp['instanceRevision']),
      targetPath: resp['targetPath'] as String,
      diffPreview: resp['diffPreview'] as String,
      mappings: rawMappings
          .cast<Map<String, dynamic>>()
          .map(
            (m) => ExportFieldMapping(
              fieldName: m['fieldName'] as String,
              fidelity: _parseFidelity(m['fidelity'] as String?),
              detail: m['detail'] as String? ?? '',
            ),
          )
          .toList(),
      stale: resp['stale'] == true,
      blockedByUnsupportedRequiredProperty:
          resp['blockedByUnsupportedRequiredProperty'] == true,
    );
  }

  @override
  Future<ApplyConfigResult> applyConfigExport({
    required ExportDiffPlan plan,
    required String applyApprovalId,
    required String requestId,
  }) async {
    final resp = await _invoke(
      'applyConfigExport',
      requestId: requestId,
      payload: {
        'planId': plan.planId,
        'planDigest': plan.planDigest,
        'applyApprovalId': applyApprovalId,
      },
    );
    return ApplyConfigResult(
      applied: resp['applied'] == true,
      partialOrUnknown: resp['partialOrUnknown'] == true,
      detail: resp['detail'] as String? ?? '',
    );
  }

  @override
  Future<ExecutionAttemptView> prepareAndStartRun({
    required String taskId,
    required String executionApprovalId,
    String? transferApprovalId,
    required String requestId,
  }) async {
    final resp = await _invoke(
      'prepareAndStartRun',
      requestId: requestId,
      payload: {
        'taskId': taskId,
        'executionApprovalId': executionApprovalId,
        'transferApprovalId': ?transferApprovalId,
      },
    );
    return _parseAttempt(resp);
  }

  @override
  Future<ExecutionAttemptView> requestCancel({
    required String attemptId,
    required String requestId,
  }) async {
    final resp = await _invoke(
      'requestCancel',
      requestId: requestId,
      payload: {'attemptId': attemptId},
    );
    return _parseAttempt(resp);
  }

  @override
  Future<ExecutionAttemptView> pollObservation({
    required String attemptId,
    required int afterSequence,
  }) async {
    final resp = await _invoke(
      'pollObservation',
      payload: {'attemptId': attemptId, 'afterSequence': afterSequence},
    );
    return _parseAttempt(resp);
  }

  @override
  Future<ExecutionAttemptView> fetchSnapshotForAttempt(String attemptId) async {
    final resp = await _invoke(
      'fetchSnapshotForAttempt',
      payload: {'attemptId': attemptId},
    );
    return _parseAttempt(resp);
  }

  @override
  Future<List<EvaluationHistoryItem>> fetchEvaluationHistory(
    String workspaceId,
  ) async {
    final resp = await _invoke(
      'fetchEvaluationHistory',
      payload: {'workspaceId': workspaceId},
    );
    final raw = (resp['items'] as List?) ?? const [];
    return raw.cast<Map<String, dynamic>>().map((item) {
      return EvaluationHistoryItem(
        evaluationId: item['evaluationId'] as String,
        attemptId: item['attemptId'] as String,
        verdict: item['verdict'] as String,
        manifestDigest: item['manifestDigest'] as String,
        workspaceDriftDetected: item['workspaceDriftDetected'] == true,
        summary: item['summary'] as String? ?? '',
      );
    }).toList();
  }

  @override
  Future<CostSummaryView> fetchCostSummary(String workspaceId) async {
    final resp = await _invoke(
      'fetchCostSummary',
      payload: {'workspaceId': workspaceId},
    );
    return CostSummaryView(
      status: _parseCostStatus(resp['status'] as String?),
      currency: resp['currency'] as String?,
      amountMicroUsd: (resp['amountMicroUsd'] as num?)?.toInt(),
      sourceBasis: resp['sourceBasis'] as String? ?? 'unknown',
      unknownCount: (resp['unknownCount'] as num?)?.toInt() ?? 0,
      subscriptionIncludedCount:
          (resp['subscriptionIncludedCount'] as num?)?.toInt() ?? 0,
    );
  }
}
