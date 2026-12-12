import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../auth_family/application/auth_providers.dart';
import '../../auth_family/application/family_providers.dart';

final childWorksheetOwnerProvider = Provider.autoDispose
    .family<String?, ({String family, String child})>((ref, target) {
      final owner = ref.watch(authAccountIdProvider);
      if (owner == null || ref.watch(signingOutProvider)) return null;
      final directory = ref.watch(familiesProvider);
      if (directory.hasError) return null;
      final children = directory.valueOrNull?.expand(
        (family) => family.children,
      );
      if (children == null || children.isEmpty) return null;
      final selected = ref.watch(selectedChildIdProvider);
      final home = children.firstWhere(
        (item) => item.id == selected,
        orElse: () => children.first,
      );
      return home.familyId == target.family && home.id == target.child
          ? owner
          : null;
    });
