import 'dart:async';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:learning_planet/features/worksheets/data/child_worksheet_repository.dart';
import 'package:learning_planet/features/worksheets/data/worksheet_repository.dart';
import 'support/mock_supabase.dart';

void main() {
  late MockSupabase backend;
  late ChildWorksheetRepository repository;
  final pdf = [...'%PDF-1.4\n'.codeUnits, 0x9c, 0xfe, 0xff];
  late Map<String, dynamic> manifest;
  setUp(() async {
    backend = MockSupabase();
    await backend.signIn();
    repository = SupabaseChildWorksheetRepository(backend.client);
    manifest = {
      'id': 'sheet',
      'child_id': 'child',
      'status': 'ready',
      'byte_size': pdf.length,
      'sha256': sha256.convert(pdf).toString(),
    };
  });
  tearDown(() => backend.close());

  test(
    'ordered child request sends no answer options and exports the exact verified binary',
    () async {
      backend.handle = (r) {
        final body = MockSupabase.body(r);
        switch (r.url.pathSegments.last) {
          case 'request_child_worksheet':
            expect(body, {
              'target_child_id': 'child',
              'question_ids': ['pinyin', 'math'],
              'request_id': 'sheet',
            });
            return MockSupabase.json(r, 'sheet');
          case 'read_child_worksheet':
            expect(body, {
              'target_child_id': 'child',
              'target_worksheet_id': 'sheet',
            });
            return MockSupabase.json(r, manifest);
          case 'worksheet-render':
            expect(body['child_id'], 'child');
            expect(body['worksheet_id'], 'sheet');
            if (body['mode'] == 'child') {
              return MockSupabase.json(r, {
                'id': 'sheet',
                'status': 'running',
              }, status: 202);
            }
            expect(body['mode'], 'child_download');
            expect(r.headers['Accept'], 'application/octet-stream');
            return http.Response.bytes(
              pdf,
              200,
              headers: {'Content-Type': 'application/octet-stream'},
              request: r,
            );
          default:
            fail('Unexpected worksheet endpoint ${r.url.path}');
        }
      };
      expect(
        await repository.create('child', ['pinyin', 'math'], 'sheet'),
        'sheet',
      );
      await repository.generate('child', 'sheet');
      expect(await repository.download('child', 'sheet'), pdf);
      manifest['sha256'] = '0' * 64;
      await expectLater(
        repository.download('child', 'sheet'),
        throwsStateError,
      );
    },
  );

  test(
    'a mismatched child or a removed file stops before the binary request',
    () async {
      backend.handle = (r) => MockSupabase.json(r, manifest);
      manifest['child_id'] = 'sibling';
      await expectLater(
        repository.download('child', 'sheet'),
        throwsA(isA<WorksheetFileUnavailable>()),
      );
      manifest['child_id'] = 'child';
      manifest['status'] = 'deleted';
      await expectLater(
        repository.download('child', 'sheet'),
        throwsA(isA<WorksheetFileUnavailable>()),
      );
      expect(backend.calls.map((r) => r.url.pathSegments.last), [
        'read_child_worksheet',
        'read_child_worksheet',
      ]);
    },
  );

  test(
    'a download from the previous signed-in account cannot return its bytes',
    () async {
      final requested = Completer<void>(), release = Completer<void>();
      backend.handle = (r) async {
        if (r.url.pathSegments.last == 'read_child_worksheet') {
          return MockSupabase.json(r, manifest);
        }
        requested.complete();
        await release.future;
        return http.Response.bytes(
          pdf,
          200,
          headers: {'Content-Type': 'application/octet-stream'},
          request: r,
        );
      };
      final result = repository.download('child', 'sheet');
      await requested.future;
      await backend.signIn('10000000-0000-0000-0000-000000000002');
      release.complete();
      await expectLater(result, throwsStateError);
    },
  );
}
