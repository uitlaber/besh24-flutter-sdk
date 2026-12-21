import '../../core/result.dart';
import '../entities/identity.dart';
import '../repositories/identity_repository.dart';

/// Replaces the anonymous identity with a freshly minted one (logout or
/// account switch) — mirrors the shim's `rotateIdentity`.
///
/// On success the new pair is persisted. On failure nothing is persisted and
/// the caller must not treat the old identity as the new one.
class RotateIdentity {
  /// Creates the use-case.
  RotateIdentity(this._repository, {this.onRotated});

  final IdentityRepository _repository;

  /// Invoked with the previous identity as soon as the server issued the new
  /// one, before it is persisted (used to drop the previous owner's events).
  final Future<void> Function(Identity previous)? onRotated;

  /// Rotates [current] and persists the result.
  Future<Result<Identity>> call(Identity current) async {
    final rotated = await _repository.rotateRemote(current);
    if (rotated case Ok<Identity>(:final value)) {
      await onRotated?.call(current);
      await _repository.save(value);
    }
    return rotated;
  }
}
