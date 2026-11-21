import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oches_desktop/core/core_client.dart';
import 'package:oches_desktop/core/core_models.dart';
import 'package:oches_desktop/core/macos_rpc_core_client.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const rpcChannel = MethodChannel('com.oches.core/rpc');

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(rpcChannel, null);
  });

  test(
    'missing native RPC handler fails closed on connect and operations',
    () async {
      const client = MacOSRPCCoreClient();
      final snap = await client.connectAndInspect();
      expect(snap.connected, isFalse);
      await expectLater(
        () => client.previewScope('/tmp/project'),
        throwsA(isA<CoreUnavailableException>()),
      );
    },
  );

  test(
    'PlatformException UNAVAILABLE from XPC gate fails closed cleanly',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(rpcChannel, (call) async {
            throw PlatformException(
              code: 'UNAVAILABLE',
              message: 'Core XPC signing missing',
            );
          });
      const client = MacOSRPCCoreClient();
      final snap = await client.connectAndInspect();
      expect(snap.connected, isFalse);
      await expectLater(
        () => client.fetchCostSummary('ws-1'),
        throwsA(isA<CoreUnavailableException>()),
      );
    },
  );

  test(
    'encodes protocolMajor/minor envelope and decodes live Core JSON responses',
    () async {
      final recordedOps = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(rpcChannel, (call) async {
            expect(call.method, 'dispatch');
            final req =
                jsonDecode(call.arguments as String) as Map<String, dynamic>;
            expect(req['protocolMajor'], 1);
            expect(req['protocolMinor'], 0);
            final op = req['operation'] as String;
            recordedOps.add(op);
            switch (op) {
              case 'connectAndInspect':
                return jsonEncode({
                  'ok': true,
                  'connected': true,
                  'workspaceId': 'ws-live',
                  'protocolVersion': '1.0',
                  'activeAttempt': null,
                });
              case 'previewScope':
                return jsonEncode({
                  'ok': true,
                  'workspaceId': 'ws-live',
                  'workspacePath': '/tmp/project',
                  'scopeDigest': 'deadbeef',
                  'includedFileCount': 12,
                  'excludedPatterns': ['.env', '.git'],
                  'symlinkPaths': <String>[],
                });
              case 'fetchCostSummary':
                return jsonEncode({
                  'ok': true,
                  'status': 'UNKNOWN',
                  'currency': null,
                  'amountMicroUsd': null,
                  'sourceBasis': 'no recorded attempts yet',
                  'unknownCount': 0,
                  'subscriptionIncludedCount': 0,
                });
              default:
                return jsonEncode({'ok': false, 'code': 'UNSUPPORTED'});
            }
          });

      const client = MacOSRPCCoreClient(workspaceId: 'ws-live');
      final snap = await client.connectAndInspect();
      expect(snap.connected, isTrue);
      expect(snap.workspaceId, 'ws-live');

      final preview = await client.previewScope('/tmp/project');
      expect(preview.includedFileCount, 12);
      expect(preview.scopeDigest, 'deadbeef');

      final cost = await client.fetchCostSummary('ws-live');
      expect(cost.status, CostStatus.unknown);
      expect(cost.amountMicroUsd, isNull);
      expect(recordedOps, [
        'connectAndInspect',
        'previewScope',
        'fetchCostSummary',
      ]);
    },
  );
}
