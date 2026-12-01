import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../auth_family/application/auth_providers.dart';
import '../../auth_family/application/family_providers.dart';

typedef AiChildReviewAccess = ({
  String owner,
  String homeChild,
  int revision,
  DateTime until,
});

final aiChildReviewAccessProvider = Provider.autoDispose
    .family<AiChildReviewAccess?, ({String family, String child})>((
      ref,
      target,
    ) {
      final owner = ref.watch(authAccountIdProvider);
      final until = ref.watch(parentAuthorizedUntilProvider);
      if (ref.watch(signingOutProvider) ||
          ref.watch(activeParentFamilyProvider) != target.family ||
          owner == null ||
          until == null) {
        return null;
      }
      final directory = ref.watch(familiesProvider);
      if (directory.hasError) return null;
      final children = directory.valueOrNull?.expand(
        (family) => family.children,
      );
      if (children == null ||
          !children.any(
            (child) =>
                child.familyId == target.family && child.id == target.child,
          )) {
        return null;
      }
      // The family overview can open another child's question without switching home.
      final selected = ref.watch(selectedChildIdProvider);
      final home =
          children.where((child) => child.id == selected).firstOrNull ??
          children.first;
      return (
        owner: owner,
        homeChild: home.id,
        revision: ref.watch(parentAuthorizationRevisionProvider),
        until: until,
      );
    });

bool hasAiChildReviewAccess(
  WidgetRef ref,
  ({String family, String child}) target,
  AiChildReviewAccess? opened,
) =>
    opened != null &&
    ref.read(aiChildReviewAccessProvider(target)) == opened &&
    opened.until.isAfter(ref.read(parentAuthorizationNowProvider)());
