import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:learning_planet/features/wrong_questions/data/question_catalog.dart';
import 'package:learning_planet/features/wrong_questions/domain/question_filter.dart';

Override worksheetCatalogOverride(List<Map<String, dynamic>> rows) =>
    questionCatalogRepositoryProvider.overrideWithValue(
      WorksheetTestCatalog(rows),
    );

class WorksheetTestCatalog implements QuestionCatalogRepository {
  WorksheetTestCatalog(this.rows, {this.pageSize = 50});

  final List<Map<String, dynamic>> rows;
  final int pageSize;
  final requests = <({QuestionCatalogScope scope, int offset})>[];

  @override
  Future<QuestionCatalogPage> page(
    QuestionCatalogScope scope, [
    Map<String, dynamic>? cursor,
  ]) async {
    final offset = cursor?['offset'] as int? ?? 0;
    requests.add((scope: scope, offset: offset));
    final matching = rows
        .where(
          (row) =>
              (row['child_id'] == null || row['child_id'] == scope.child) &&
              row['review_kind'] == scope.kind &&
              matchesQuestion(
                row,
                keyword: scope.keyword,
                subject: scope.subject,
                mastery: scope.mastery,
                archive: scope.archive,
              ),
        )
        .toList();
    return QuestionCatalogPage(
      items: matching.skip(offset).take(pageSize).toList(),
      syncedAt: DateTime.utc(2026),
      next: matching.length > offset + pageSize
          ? {'offset': offset + pageSize}
          : null,
    );
  }

  @override
  void dispose() {}
}
